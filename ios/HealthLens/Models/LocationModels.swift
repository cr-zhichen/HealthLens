import CoreLocation
import Foundation

enum LocationReportSource: String, Codable, Equatable {
    case significantChange = "significant_change"
    case visit
    case geofenceEnter = "geofence_enter"
    case geofenceExit = "geofence_exit"
    case onDemand = "on_demand"
    case manual
}

struct LocationPlaceFence: Codable, Identifiable, Equatable {
    let id: UUID
    var label: String
    var latitude: Double
    var longitude: Double
    var radiusMeters: Double

    init(
        id: UUID = UUID(),
        label: String,
        latitude: Double,
        longitude: Double,
        radiusMeters: Double = 200
    ) {
        self.id = id
        self.label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        self.latitude = latitude
        self.longitude = longitude
        self.radiusMeters = min(1000, max(100, radiusMeters))
    }

    var regionIdentifier: String {
        "hl_fence_\(id.uuidString)"
    }
}

struct LocationSnapshotPayload: Codable, Equatable {
    let recordedAt: Int64
    let source: LocationReportSource
    let latitude: Double
    let longitude: Double
    let horizontalAccuracyM: Double?
    let country: String?
    let region: String?
    let city: String?
    let district: String?
    let localityDetail: String?
    let placeLabel: String?
    let locationTimezone: String?

    var displaySummary: String {
        ResolvedLocationSemantics(
            country: country,
            region: region,
            city: city,
            district: district,
            localityDetail: localityDetail,
            locationTimezone: locationTimezone,
            placeLabel: placeLabel
        ).displaySummary
    }
}

struct LocationVisitPayload: Codable, Equatable {
    let id: String
    let arrivalAt: Int64
    let departureAt: Int64?
    let latitude: Double
    let longitude: Double
    let horizontalAccuracyM: Double?
    let country: String?
    let region: String?
    let city: String?
    let district: String?
    let localityDetail: String?
    let placeLabel: String?
    let locationTimezone: String?
}

struct LocationReportRequest: Codable, Equatable {
    var syncRequestId: String?
    var current: LocationSnapshotPayload?
    var visits: [LocationVisitPayload]
    var clearVisits: Bool?
}

struct LocationReportResponse: Codable {
    let ok: Bool
    let updatedAt: Int64?
}

struct ResolvedLocationSemantics: Equatable {
    let country: String?
    let region: String?
    let city: String?
    let district: String?
    let localityDetail: String?
    let locationTimezone: String?
    let placeLabel: String?

    var displaySummary: String {
        var parts: [String] = []
        if let city, !city.isEmpty {
            parts.append(city)
        } else if let region, !region.isEmpty {
            parts.append(region)
        }
        if let district, !district.isEmpty {
            parts.append(district)
        }
        let area = parts.joined(separator: " ")
        if let placeLabel, !placeLabel.isEmpty {
            return area.isEmpty ? placeLabel : "\(area) · \(placeLabel)"
        }
        return area.isEmpty ? "已更新位置" : area
    }
}

enum PlacemarkSemanticExtractor {
    static func extract(
        country: String?,
        administrativeArea: String?,
        locality: String?,
        subLocality: String?,
        areasOfInterest: [String]?,
        thoroughfare: String?,
        timeZoneIdentifier: String?,
        placeLabel: String? = nil
    ) -> ResolvedLocationSemantics {
        let resolvedCountry = clean(country)
        let resolvedRegion = clean(administrativeArea)
        // 直辖市（如上海、北京）在 CLPlacemark 中常只有 administrativeArea 而 locality 为空
        let resolvedCity = clean(locality) ?? resolvedRegion
        let resolvedDistrict = clean(subLocality)
        let resolvedDetail = areasOfInterest?.compactMap(clean).first ?? clean(thoroughfare)
        let resolvedTz = clean(timeZoneIdentifier)
        return ResolvedLocationSemantics(
            country: resolvedCountry,
            region: resolvedRegion,
            city: resolvedCity,
            district: resolvedDistrict,
            localityDetail: resolvedDetail,
            locationTimezone: resolvedTz,
            placeLabel: clean(placeLabel)
        )
    }

    static func extract(from placemark: CLPlacemark?, placeLabel: String? = nil) -> ResolvedLocationSemantics {
        extract(
            country: placemark?.country,
            administrativeArea: placemark?.administrativeArea,
            locality: placemark?.locality,
            subLocality: placemark?.subLocality,
            areasOfInterest: placemark?.areasOfInterest,
            thoroughfare: placemark?.thoroughfare,
            timeZoneIdentifier: placemark?.timeZone?.identifier,
            placeLabel: placeLabel
        )
    }

    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

enum LocationFenceMatcher {
    /// 匹配当前坐标命中的用户自定义地点围栏；同时命中多个重叠围栏时取中心最近的一个。
    static func matchLabel(
        latitude: Double,
        longitude: Double,
        fences: [LocationPlaceFence],
        excludingId: UUID? = nil
    ) -> String? {
        guard !fences.isEmpty else { return nil }
        let current = CLLocation(latitude: latitude, longitude: longitude)
        var best: (label: String, distance: CLLocationDistance)?
        for fence in fences where !fence.label.isEmpty && fence.id != excludingId {
            let center = CLLocation(latitude: fence.latitude, longitude: fence.longitude)
            let distance = current.distance(from: center)
            if distance <= fence.radiusMeters {
                if best == nil || distance < best!.distance {
                    best = (fence.label, distance)
                }
            }
        }
        return best?.label
    }
}

enum LocationReportDeduplicator {
    static let minimumIntervalSeconds: TimeInterval = 180
    static let minimumDistanceMeters: CLLocationDistance = 150

    /// 对高频后台 significant_change 做时间和距离防抖；按需刷新、手动刷新、停留和围栏进出始终放行。
    static func shouldUpload(
        source: LocationReportSource,
        latitude: Double,
        longitude: Double,
        placeLabel: String?,
        recordedAt: Date,
        lastUploadedLatitude: Double?,
        lastUploadedLongitude: Double?,
        lastUploadedPlaceLabel: String?,
        lastUploadedAt: Date?
    ) -> Bool {
        guard source == .significantChange else { return true }
        guard let lastLat = lastUploadedLatitude,
              let lastLon = lastUploadedLongitude,
              let lastAt = lastUploadedAt else {
            return true
        }
        if placeLabel != lastUploadedPlaceLabel {
            return true
        }
        let elapsed = recordedAt.timeIntervalSince(lastAt)
        if elapsed >= minimumIntervalSeconds {
            return true
        }
        let distance = CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: lastLat, longitude: lastLon))
        return distance >= minimumDistanceMeters
    }
}
