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

/// 中国大陆 WGS-84（CoreLocation / CLCircularRegion）与 GCJ-02（Apple MapKit / MKLocalSearch）坐标互转。
/// 非中国大陆地区（含港澳台及海外）保持原坐标不变。
enum ChinaCoordinateConverter {
    private static let a: Double = 6378245.0
    private static let ee: Double = 0.00669342162296594323

    static func shouldTransform(
        latitude: Double,
        longitude: Double,
        isoCountryCode: String? = nil
    ) -> Bool {
        if let code = isoCountryCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
            return code.uppercased() == "CN"
        }
        // 大陆基础经纬度包络框
        guard (18.15...53.56).contains(latitude), (73.50...135.09).contains(longitude) else {
            return false
        }
        // 排除香港、澳门、台湾、朝鲜半岛及西南邻国海域区域
        if (22.14...22.51).contains(latitude) && (113.82...114.44).contains(longitude) {
            return false
        }
        if (22.10...22.215).contains(latitude) && (113.52...113.60).contains(longitude) {
            return false
        }
        if (21.85...25.35).contains(latitude) && (119.90...122.25).contains(longitude) {
            return false
        }
        if (33.0...40.0).contains(latitude) && (124.5...131.5).contains(longitude) {
            return false
        }
        if (latitude < 21.5 && longitude < 108.0) || (latitude < 22.8 && longitude < 102.0) {
            return false
        }
        return true
    }

    static func wgs84ToGcj02(
        latitude: Double,
        longitude: Double,
        isoCountryCode: String? = nil
    ) -> CLLocationCoordinate2D {
        guard shouldTransform(latitude: latitude, longitude: longitude, isoCountryCode: isoCountryCode) else {
            return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
        return wgs84ToGcj02Raw(latitude: latitude, longitude: longitude)
    }

    static func gcj02ToWgs84(
        latitude: Double,
        longitude: Double,
        isoCountryCode: String? = nil
    ) -> CLLocationCoordinate2D {
        guard shouldTransform(latitude: latitude, longitude: longitude, isoCountryCode: isoCountryCode) else {
            return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
        // 4 次不动点迭代反解，误差收敛至 < 0.01 米
        var wgsLat = latitude
        var wgsLon = longitude
        for _ in 0..<4 {
            let projected = wgs84ToGcj02Raw(latitude: wgsLat, longitude: wgsLon)
            wgsLat -= (projected.latitude - latitude)
            wgsLon -= (projected.longitude - longitude)
        }
        return CLLocationCoordinate2D(latitude: wgsLat, longitude: wgsLon)
    }

    private static func wgs84ToGcj02Raw(latitude: Double, longitude: Double) -> CLLocationCoordinate2D {
        let dLatRaw = transformLat(x: longitude - 105.0, y: latitude - 35.0)
        let dLonRaw = transformLon(x: longitude - 105.0, y: latitude - 35.0)
        let radLat = latitude / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1.0 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        let dLat = (dLatRaw * 180.0) / ((a * (1.0 - ee)) / (magic * sqrtMagic) * .pi)
        let dLon = (dLonRaw * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return CLLocationCoordinate2D(latitude: latitude + dLat, longitude: longitude + dLon)
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(x: Double, y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }
}
