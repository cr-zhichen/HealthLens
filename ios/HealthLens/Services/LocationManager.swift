import CoreLocation
import Foundation
import MapKit

enum LocationAccessError: LocalizedError {
    case notAuthorized
    case timeout

    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "未开启系统定位权限，请在系统设置中允许访问位置"
        case .timeout:
            return "获取当前位置超时，请稍后重试"
        }
    }
}

/// 低功耗后台位置管理器：仅使用 Significant-Change、CLVisit、自定义 CLCircularRegion 围栏与按需单次 requestLocation()，
/// 不开启持续 GPS 追踪（startUpdatingLocation）。
@MainActor
final class LocationManager: NSObject, ObservableObject {
    private let manager = CLLocationManager()

    @Published private(set) var authorizationStatus: CLAuthorizationStatus

    var onBackgroundLocation: ((CLLocation, LocationReportSource) async -> Void)?
    var onVisit: ((CLVisit) async -> Void)?
    var onRegionTransition: ((String, Bool) async -> Void)?
    var onAuthorizationChanged: ((CLAuthorizationStatus) async -> Void)?

    private var pendingAlwaysUpgrade = false
    private var pendingLocationContinuations: [CheckedContinuation<CLLocation, Error>] = []
    private var requestTimeoutTask: Task<Void, Never>?
    private var geocodeCache: (location: CLLocation, semantics: ResolvedLocationSemantics, hasNearby: Bool, at: Date)?

    private static var supportsBackgroundLocationMode: Bool {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        return modes.contains("location")
    }

    override init() {
        self.authorizationStatus = manager.authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.pausesLocationUpdatesAutomatically = false
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse
    }

    var statusDescription: String {
        switch authorizationStatus {
        case .authorizedAlways:
            return "始终允许（后台定位已就绪）"
        case .authorizedWhenInUse:
            return "仅使用期间允许（建议在系统设置改为始终）"
        case .denied, .restricted:
            return "定位权限已关闭"
        case .notDetermined:
            return "尚未授权定位"
        @unknown default:
            return "未知定位状态"
        }
    }

    /// 遵循 iOS 两步授权流程：先申请使用期间权限，获得后立即衔接申请「始终」后台定位权限。
    func requestAlwaysPermission() {
        switch manager.authorizationStatus {
        case .notDetermined:
            pendingAlwaysUpgrade = true
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            pendingAlwaysUpgrade = false
            manager.requestAlwaysAuthorization()
        case .authorizedAlways, .denied, .restricted:
            pendingAlwaysUpgrade = false
        @unknown default:
            break
        }
    }

    func configureMonitoring(enabled: Bool, fences: [LocationPlaceFence]) {
        guard enabled, isAuthorized else {
            stopAllMonitoring()
            return
        }

        if Self.supportsBackgroundLocationMode {
            manager.allowsBackgroundLocationUpdates = true
        }
        manager.pausesLocationUpdatesAutomatically = false

        if CLLocationManager.significantLocationChangeMonitoringAvailable() {
            manager.startMonitoringSignificantLocationChanges()
        }
        manager.startMonitoringVisits()
        syncGeofences(fences)
    }

    func stopAllMonitoring() {
        manager.stopMonitoringSignificantLocationChanges()
        manager.stopMonitoringVisits()
        for region in manager.monitoredRegions where region.identifier.hasPrefix("hl_fence_") {
            manager.stopMonitoring(for: region)
        }
        if Self.supportsBackgroundLocationMode {
            manager.allowsBackgroundLocationUpdates = false
        }
        geocodeCache = nil
        if !pendingLocationContinuations.isEmpty {
            resolvePendingLocations(with: .failure(CancellationError()))
        }
    }

    private func syncGeofences(_ fences: [LocationPlaceFence]) {
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return }
        let capped = Array(fences.prefix(20))
        let desiredIds = Set(capped.map(\.regionIdentifier))

        for region in manager.monitoredRegions where region.identifier.hasPrefix("hl_fence_") {
            if !desiredIds.contains(region.identifier) {
                manager.stopMonitoring(for: region)
            }
        }

        let maxRadius = max(100.0, min(1000.0, manager.maximumRegionMonitoringDistance))
        for fence in capped {
            let center = CLLocationCoordinate2D(latitude: fence.latitude, longitude: fence.longitude)
            let radius = min(maxRadius, max(100.0, fence.radiusMeters))
            let region = CLCircularRegion(center: center, radius: radius, identifier: fence.regionIdentifier)
            region.notifyOnEntry = true
            region.notifyOnExit = true
            manager.startMonitoring(for: region)
        }
    }

    /// 单次低功耗定位（供 APNs 静默推送按需刷新、锁屏刷新与手动刷新使用）。
    func requestSingleLocation(timeoutSeconds: TimeInterval = 12) async throws -> CLLocation {
        guard isAuthorized else {
            throw LocationAccessError.notAuthorized
        }
        if Self.supportsBackgroundLocationMode {
            manager.allowsBackgroundLocationUpdates = true
        }

        return try await withCheckedThrowingContinuation { continuation in
            let shouldStart = pendingLocationContinuations.isEmpty
            pendingLocationContinuations.append(continuation)
            guard shouldStart else { return }

            manager.requestLocation()
            requestTimeoutTask?.cancel()
            requestTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled, let self, !self.pendingLocationContinuations.isEmpty else {
                    return
                }
                if let cached = self.manager.location,
                   Date().timeIntervalSince(cached.timestamp) <= 120,
                   cached.horizontalAccuracy >= 0,
                   cached.horizontalAccuracy <= 500 {
                    self.resolvePendingLocations(with: .success(cached))
                } else {
                    self.resolvePendingLocations(with: .failure(LocationAccessError.timeout))
                }
            }
        }
    }

    private func resolvePendingLocations(with result: Result<CLLocation, Error>) {
        requestTimeoutTask?.cancel()
        requestTimeoutTask = nil
        let continuations = pendingLocationContinuations
        pendingLocationContinuations.removeAll()
        for continuation in continuations {
            continuation.resume(with: result)
        }
    }

    /// 手机端反地理编码为城市 / 行政区 / 街道 / 地标，并可选检索周边 250m 内最近 5 个地标（内置 150m 缓存防频控）。
    func resolveSemantics(
        for location: CLLocation,
        fences: [LocationPlaceFence],
        overridePlaceLabel: String? = nil,
        excludingFenceId: UUID? = nil,
        includeNearby: Bool = true
    ) async -> ResolvedLocationSemantics {
        let placeLabel = overridePlaceLabel ?? LocationFenceMatcher.matchLabel(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            fences: fences,
            excludingId: excludingFenceId
        )

        if let cache = geocodeCache,
           (!includeNearby || cache.hasNearby),
           location.distance(from: cache.location) < 150,
           Date().timeIntervalSince(cache.at) < 12 * 3600,
           cache.semantics.city != nil {
            return ResolvedLocationSemantics(
                country: cache.semantics.country,
                region: cache.semantics.region,
                city: cache.semantics.city,
                district: cache.semantics.district,
                street: cache.semantics.street,
                landmark: cache.semantics.landmark,
                nearbyPlaces: includeNearby ? cache.semantics.nearbyPlaces : [],
                locationTimezone: cache.semantics.locationTimezone,
                placeLabel: placeLabel
            )
        }

        let placemark = await reverseGeocodeWithTimeout(location: location, timeoutSeconds: 6)
        let base = PlacemarkSemanticExtractor.extract(from: placemark, placeLabel: placeLabel)

        var nearbyPlaces: [NearbyPlacePayload] = []
        var nearbySucceeded = false
        if includeNearby {
            let searchCenter = ChinaCoordinateConverter.wgs84ToGcj02(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                isoCountryCode: placemark?.isoCountryCode
            )
            let nearbyResult = await fetchNearbyPlacesWithTimeout(
                center: searchCenter,
                radiusMeters: NearbyPlaceExtractor.defaultRadiusMeters,
                excludingLandmark: base.landmark,
                timeoutSeconds: 3.5
            )
            nearbyPlaces = nearbyResult.places
            nearbySucceeded = nearbyResult.succeeded
        }

        let extracted = ResolvedLocationSemantics(
            country: base.country,
            region: base.region,
            city: base.city,
            district: base.district,
            street: base.street,
            landmark: base.landmark,
            nearbyPlaces: nearbyPlaces,
            locationTimezone: base.locationTimezone,
            placeLabel: placeLabel
        )
        if extracted.city != nil {
            let cachedNearbyValid = includeNearby && nearbySucceeded
            let shouldPreserveExistingNearby = !cachedNearbyValid && (geocodeCache?.hasNearby == true)
                && (geocodeCache.map { location.distance(from: $0.location) < 150 } ?? false)
            if !shouldPreserveExistingNearby {
                geocodeCache = (location, extracted, cachedNearbyValid, Date())
            }
        }
        return extracted
    }

    private func fetchNearbyPlacesWithTimeout(
        center: CLLocationCoordinate2D,
        radiusMeters: CLLocationDistance,
        excludingLandmark: String?,
        timeoutSeconds: TimeInterval
    ) async -> (places: [NearbyPlacePayload], succeeded: Bool) {
        let request = MKLocalPointsOfInterestRequest(center: center, radius: radiusMeters)
        let search = MKLocalSearch(request: request)
        return await withCheckedContinuation { continuation in
            var resumed = false
            let finish: @MainActor ([NearbyPlacePayload], Bool) -> Void = { items, succeeded in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: (items, succeeded))
            }
            let timeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                search.cancel()
                finish([], false)
            }
            search.start { response, error in
                let isNoResult = (error as? MKError)?.code == .placemarkNotFound
                let succeeded = error == nil || isNoResult
                let candidates = (response?.mapItems ?? []).map { item in
                    NearbyPlaceExtractor.RawCandidate(
                        name: item.name,
                        category: item.pointOfInterestCategory,
                        latitude: item.placemark.coordinate.latitude,
                        longitude: item.placemark.coordinate.longitude
                    )
                }
                let extracted = NearbyPlaceExtractor.extract(
                    from: candidates,
                    centerLatitude: center.latitude,
                    centerLongitude: center.longitude,
                    radiusMeters: radiusMeters,
                    maxItems: NearbyPlaceExtractor.maxItems,
                    excludingLandmark: excludingLandmark
                )
                Task { @MainActor in
                    timeoutTask.cancel()
                    finish(extracted, succeeded)
                }
            }
        }
    }

    private func reverseGeocodeWithTimeout(
        location: CLLocation,
        timeoutSeconds: TimeInterval
    ) async -> CLPlacemark? {
        // 每次请求使用独立 CLGeocoder 实例并在超时时显式 cancelGeocode()，避免并发互canceling 或阻塞后台窗口
        let localGeocoder = CLGeocoder()
        let locale = Locale(identifier: "zh_CN")
        return await withCheckedContinuation { continuation in
            var resumed = false
            let finish: @MainActor (CLPlacemark?) -> Void = { placemark in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: placemark)
            }
            let timeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                localGeocoder.cancelGeocode()
                finish(nil)
            }
            localGeocoder.reverseGeocodeLocation(location, preferredLocale: locale) { placemarks, _ in
                Task { @MainActor in
                    timeoutTask.cancel()
                    finish(placemarks?.first)
                }
            }
        }
    }
}

extension LocationManager: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            if status == .authorizedWhenInUse && self.pendingAlwaysUpgrade {
                self.pendingAlwaysUpgrade = false
                self.manager.requestAlwaysAuthorization()
            } else if status != .notDetermined {
                self.pendingAlwaysUpgrade = false
            }
            await self.onAuthorizationChanged?(status)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last, latest.horizontalAccuracy >= 0 else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.pendingLocationContinuations.isEmpty {
                self.resolvePendingLocations(with: .success(latest))
            } else {
                await self.onBackgroundLocation?(latest, .significantChange)
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, !self.pendingLocationContinuations.isEmpty else { return }
            if let clErr = error as? CLError, clErr.code == .locationUnknown {
                // 瞬态定位中错误，继续等待有效结果或超时兜底
                return
            }
            self.resolvePendingLocations(with: .failure(error))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        guard CLLocationCoordinate2DIsValid(visit.coordinate) else { return }
        Task { @MainActor [weak self] in
            await self?.onVisit?(visit)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        guard region.identifier.hasPrefix("hl_fence_") else { return }
        let fenceId = String(region.identifier.dropFirst("hl_fence_".count))
        Task { @MainActor [weak self] in
            await self?.onRegionTransition?(fenceId, true)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        guard region.identifier.hasPrefix("hl_fence_") else { return }
        let fenceId = String(region.identifier.dropFirst("hl_fence_".count))
        Task { @MainActor [weak self] in
            await self?.onRegionTransition?(fenceId, false)
        }
    }
}
