import CoreLocation
import MapKit
import SwiftUI

private struct SearchPlaceCandidate: Identifiable {
    let id = UUID()
    let name: String
    let subtitle: String
    let coordinate: CLLocationCoordinate2D
    let isoCountryCode: String?
}

struct LocationFencePickerSheet: View {
    @EnvironmentObject private var engine: SyncEngine
    @Environment(\.dismiss) private var dismiss

    private static let fallbackCoordinate = CLLocationCoordinate2D(latitude: 31.2304, longitude: 121.4737)

    @State private var label = ""
    @State private var radiusMeters: Double = 200
    @State private var searchQuery = ""
    @State private var searchResults: [SearchPlaceCandidate] = []
    @State private var isSearching = false

    @State private var selectedMapCoordinate = LocationFencePickerSheet.fallbackCoordinate
    @State private var cameraPosition: MapCameraPosition = .region(
        MKCoordinateRegion(
            center: LocationFencePickerSheet.fallbackCoordinate,
            latitudinalMeters: 900,
            longitudinalMeters: 900
        )
    )
    @State private var hasInitializedMap = false
    @State private var isLocating = false
    @State private var pinnedExactWgsCoordinate: CLLocationCoordinate2D?
    @State private var expectedProgrammaticTarget: CLLocationCoordinate2D?
    @State private var selectedIsoCountryCode: String?
    @State private var selectedAddressText = "拖动地图或搜索选择地点"
    @State private var errorMessage: String?

    @State private var searchTask: Task<Void, Never>?
    @State private var geocodeTask: Task<Void, Never>?
    @FocusState private var focusedField: Field?

    private enum Field {
        case label
        case search
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(QuietPalette.destructive)
                    }

                    PanelCard {
                        HStack(spacing: 12) {
                            Text("地点名称")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: 64, alignment: .leading)
                            TextField("例如：家、公司", text: $label)
                                .font(.subheadline)
                                .focused($focusedField, equals: .label)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 46)

                        Divider().padding(.leading, 16)

                        HStack(spacing: 8) {
                            ForEach(["家", "公司", "健身房"], id: \.self) { preset in
                                Button(preset) {
                                    label = preset
                                }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    Color(.tertiarySystemFill),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)

                        Divider().padding(.leading, 16)

                        HStack(spacing: 12) {
                            Text("围栏半径")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: 64, alignment: .leading)
                            Picker("围栏半径", selection: $radiusMeters) {
                                Text("100 米").tag(100.0)
                                Text("200 米").tag(200.0)
                                Text("500 米").tag(500.0)
                            }
                            .pickerStyle(.segmented)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }

                    PanelCard {
                        HStack(spacing: 8) {
                            TextField("搜索地点或地址", text: $searchQuery)
                                .font(.subheadline)
                                .submitLabel(.search)
                                .focused($focusedField, equals: .search)
                                .onSubmit {
                                    triggerPlaceSearch(immediate: true)
                                }
                            if isSearching {
                                ProgressView()
                                    .controlSize(.small)
                            } else if !searchQuery.isEmpty {
                                Button("清空") {
                                    searchQuery = ""
                                    searchResults = []
                                    searchTask?.cancel()
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)

                        if !searchResults.isEmpty {
                            ForEach(searchResults) { item in
                                Divider().padding(.leading, 16)
                                Button {
                                    selectSearchResult(item)
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if !item.subtitle.isEmpty {
                                            Text(item.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 9)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        ZStack {
                            Map(position: $cameraPosition) {
                                MapCircle(center: selectedMapCoordinate, radius: radiusMeters)
                                    .foregroundStyle(Color.primary.opacity(0.10))
                                    .stroke(Color.primary.opacity(0.55), lineWidth: 1.5)
                            }
                            .mapStyle(.standard)
                            .onMapCameraChange(frequency: .continuous) { context in
                                selectedMapCoordinate = context.region.center
                                if expectedProgrammaticTarget == nil, let pinned = pinnedExactWgsCoordinate {
                                    let pinnedMap = ChinaCoordinateConverter.wgs84ToGcj02(
                                        latitude: pinned.latitude,
                                        longitude: pinned.longitude,
                                        isoCountryCode: selectedIsoCountryCode
                                    )
                                    let drift = CLLocation(
                                        latitude: context.region.center.latitude,
                                        longitude: context.region.center.longitude
                                    ).distance(
                                        from: CLLocation(latitude: pinnedMap.latitude, longitude: pinnedMap.longitude)
                                    )
                                    if drift > 5 {
                                        pinnedExactWgsCoordinate = nil
                                    }
                                }
                            }
                            .onMapCameraChange(frequency: .onEnd) { context in
                                let center = context.region.center
                                selectedMapCoordinate = center
                                if let target = expectedProgrammaticTarget {
                                    let dist = CLLocation(latitude: center.latitude, longitude: center.longitude)
                                        .distance(from: CLLocation(latitude: target.latitude, longitude: target.longitude))
                                    expectedProgrammaticTarget = nil
                                    if dist < 25 {
                                        return
                                    }
                                }
                                pinnedExactWgsCoordinate = nil
                                scheduleAddressPreview(for: center)
                            }

                            // 固定中心准星针：拖动底图对齐目标地点
                            VStack(spacing: 0) {
                                Circle()
                                    .fill(Color.primary)
                                    .frame(width: 10, height: 10)
                                    .overlay(
                                        Circle()
                                            .stroke(Color(.systemBackground), lineWidth: 2)
                                    )
                                Rectangle()
                                    .fill(Color.primary)
                                    .frame(width: 2, height: 12)
                            }
                            .offset(y: -11)
                            .allowsHitTesting(false)

                            VStack {
                                Spacer()
                                HStack {
                                    Spacer()
                                    Button {
                                        Task { await centerOnCurrentLocation(timeoutSeconds: 8, reportError: true) }
                                    } label: {
                                        HStack(spacing: 5) {
                                            if isLocating {
                                                ProgressView().controlSize(.mini)
                                            }
                                            Text("定位当前")
                                                .font(.caption.weight(.medium))
                                        }
                                        .foregroundStyle(.primary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                        .background(
                                            Color(.secondarySystemGroupedBackground).opacity(0.95),
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(Color(.separator).opacity(0.7), lineWidth: 0.5)
                                        )
                                    }
                                    .disabled(isLocating)
                                    .padding(10)
                                }
                            }
                        }
                        .frame(height: 260)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color(.separator).opacity(0.55), lineWidth: 0.5)
                        )

                        Text(selectedAddressText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 2)
                    }

                    Button("保存常用地点") {
                        saveSelectedFence()
                    }
                    .disabled(label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLocating)
                    .buttonStyle(PrimaryWideButtonStyle())
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("添加常用地点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onChange(of: searchQuery) { _, _ in
                triggerPlaceSearch(immediate: false)
            }
            .task {
                guard !hasInitializedMap else { return }
                hasInitializedMap = true
                await centerOnCurrentLocation(timeoutSeconds: 5, reportError: false)
            }
            .onDisappear {
                searchTask?.cancel()
                geocodeTask?.cancel()
            }
        }
    }

    private func centerOnCurrentLocation(timeoutSeconds: TimeInterval, reportError: Bool) async {
        isLocating = true
        if reportError { errorMessage = nil }
        defer { isLocating = false }

        do {
            let loc = try await engine.locationManager.requestSingleLocation(timeoutSeconds: timeoutSeconds)
            let wgs = loc.coordinate
            let semantics = await engine.locationManager.resolveSemantics(for: loc, fences: [], includeNearby: false)
            let isoCode = await fetchIsoCountryCode(forWgs: wgs)
            let mapCoord = ChinaCoordinateConverter.wgs84ToGcj02(
                latitude: wgs.latitude,
                longitude: wgs.longitude,
                isoCountryCode: isoCode
            )
            pinnedExactWgsCoordinate = wgs
            selectedIsoCountryCode = isoCode
            moveCamera(to: mapCoord, spanMeters: max(700, radiusMeters * 3.5))
            let detail = [semantics.city, semantics.district, semantics.briefDetail]
                .compactMap { $0 }
                .joined(separator: " ")
            selectedAddressText = detail.isEmpty ? "当前位置" : "当前位置：\(detail)"
        } catch {
            if reportError {
                errorMessage = error.localizedDescription
            } else if let firstFence = engine.locationFences.last {
                let mapCoord = ChinaCoordinateConverter.wgs84ToGcj02(
                    latitude: firstFence.latitude,
                    longitude: firstFence.longitude
                )
                moveCamera(to: mapCoord, spanMeters: 1200)
                scheduleAddressPreview(for: mapCoord)
            }
        }
    }

    private func moveCamera(to coordinate: CLLocationCoordinate2D, spanMeters: CLLocationDistance) {
        expectedProgrammaticTarget = coordinate
        selectedMapCoordinate = coordinate
        cameraPosition = .region(
            MKCoordinateRegion(
                center: coordinate,
                latitudinalMeters: spanMeters,
                longitudinalMeters: spanMeters
            )
        )
    }

    private func triggerPlaceSearch(immediate: Bool) {
        searchTask?.cancel()
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }
        searchTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
            }
            isSearching = true
            defer { isSearching = false }

            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = trimmed
            request.region = MKCoordinateRegion(
                center: selectedMapCoordinate,
                latitudinalMeters: 30_000,
                longitudinalMeters: 30_000
            )
            let search = MKLocalSearch(request: request)
            guard let response = try? await search.start(), !Task.isCancelled else {
                if !Task.isCancelled { searchResults = [] }
                return
            }
            searchResults = response.mapItems.prefix(5).map { item in
                let pm = item.placemark
                let sub = [pm.locality, pm.subLocality, pm.thoroughfare, pm.subThoroughfare]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                return SearchPlaceCandidate(
                    name: item.name ?? trimmed,
                    subtitle: sub,
                    coordinate: pm.coordinate,
                    isoCountryCode: pm.isoCountryCode
                )
            }
        }
    }

    private func selectSearchResult(_ item: SearchPlaceCandidate) {
        focusedField = nil
        searchResults = []
        pinnedExactWgsCoordinate = nil
        selectedIsoCountryCode = item.isoCountryCode
        moveCamera(to: item.coordinate, spanMeters: max(700, radiusMeters * 3.5))
        selectedAddressText = item.subtitle.isEmpty
            ? "已选地点：\(item.name)"
            : "已选地点：\(item.name)（\(item.subtitle)）"
    }

    private func scheduleAddressPreview(for mapCoordinate: CLLocationCoordinate2D) {
        geocodeTask?.cancel()
        geocodeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }

            let wgsGuess = ChinaCoordinateConverter.gcj02ToWgs84(
                latitude: mapCoordinate.latitude,
                longitude: mapCoordinate.longitude
            )
            let localGeocoder = CLGeocoder()
            let location = CLLocation(latitude: wgsGuess.latitude, longitude: wgsGuess.longitude)
            let placemarks = try? await localGeocoder.reverseGeocodeLocation(
                location,
                preferredLocale: Locale(identifier: "zh_CN")
            )
            guard !Task.isCancelled else { return }
            guard let pm = placemarks?.first else {
                selectedAddressText = "拖动地图调整围栏中心"
                return
            }
            selectedIsoCountryCode = pm.isoCountryCode
            let semantics = PlacemarkSemanticExtractor.extract(from: pm)
            let detail = [semantics.city, semantics.district, semantics.briefDetail]
                .compactMap { $0 }
                .joined(separator: " ")
            selectedAddressText = detail.isEmpty ? "已选定地图位置" : "已选位置：\(detail)"
        }
    }

    private func fetchIsoCountryCode(forWgs wgs: CLLocationCoordinate2D) async -> String? {
        let localGeocoder = CLGeocoder()
        let placemarks = try? await localGeocoder.reverseGeocodeLocation(
            CLLocation(latitude: wgs.latitude, longitude: wgs.longitude),
            preferredLocale: Locale(identifier: "zh_CN")
        )
        return placemarks?.first?.isoCountryCode
    }

    private func saveSelectedFence() {
        let wgsCoordinate: CLLocationCoordinate2D
        if let exactWgs = pinnedExactWgsCoordinate {
            wgsCoordinate = exactWgs
        } else {
            wgsCoordinate = ChinaCoordinateConverter.gcj02ToWgs84(
                latitude: selectedMapCoordinate.latitude,
                longitude: selectedMapCoordinate.longitude,
                isoCountryCode: selectedIsoCountryCode
            )
        }
        engine.addLocationFence(
            label: label,
            latitude: wgsCoordinate.latitude,
            longitude: wgsCoordinate.longitude,
            radiusMeters: radiusMeters
        )
        dismiss()
    }
}
