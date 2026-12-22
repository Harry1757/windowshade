import AppKit
import AVFoundation
import Carbon
import CoreGraphics
import CoreImage
import CoreML
import CoreMedia
import CoreText
import Security
import Vision

private let mirrorBundleID = "com.apple.ScreenContinuity"

private struct ScreenWindow {
    let id: Int
    let pid: pid_t
    let layer: Int
    var isFloating: Bool { layer != 0 }
    var isChromePiP: Bool {
        guard layer == NSWindow.Level.floating.rawValue, name == "Google Chrome" else { return false }
        // Window names may be unavailable without Screen Recording access.
        let label = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["pip 모드", "picture in picture", "picture-in-picture", "화면 속 화면", "pip"].contains(label)
            || (label.isEmpty && frame.width >= 120 && frame.height >= 68)
    }

    let name: String
    let title: String
    let frame: CGRect
    var displayName: String { title.isEmpty || title == name ? name : "\(name) · \(title)" }

    init?(_ info: [String: Any]) {
        guard let bounds = info[kCGWindowBounds as String] as? [String: Any] else { return nil }
        func coordinate(_ key: String) -> CGFloat? {
            if let value = bounds[key] as? NSNumber { return CGFloat(truncating: value) }
            if let value = bounds[key] as? String, let number = Double(value) { return CGFloat(number) }
            return nil
        }
        guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.intValue,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
              layer == 0 || (NSWindow.Level.floating.rawValue..<NSWindow.Level.mainMenu.rawValue).contains(layer),
              (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
              let x = coordinate("X"), let y = coordinate("Y"),
              let width = coordinate("Width"), let height = coordinate("Height"),
              width > 60, height > 60 else { return nil }
        self.id = id
        self.pid = pid
        self.layer = layer
        self.name = info[kCGWindowOwnerName as String] as? String ?? "창"
        self.title = info[kCGWindowName as String] as? String ?? ""
        self.frame = CGRect(x: x, y: y, width: width, height: height)
    }
}

private func visibleWindows() -> [ScreenWindow] {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return info.compactMap(ScreenWindow.init).filter { window in
        guard window.pid != getpid() else { return false }
        // Keep utility windows of ordinary apps, not the Dock, menus or window manager.
        return !window.isFloating || NSRunningApplication(processIdentifier: window.pid)?.activationPolicy == .regular
    }
}

private func cocoaFrame(_ quartzFrame: CGRect, primaryHeight: CGFloat) -> CGRect {
    CGRect(x: quartzFrame.minX,
           y: primaryHeight - quartzFrame.maxY,
           width: quartzFrame.width,
           height: quartzFrame.height)
}

private func quartzFrame(_ cocoaFrame: CGRect, primaryHeight: CGFloat) -> CGRect {
    CGRect(x: cocoaFrame.minX, y: primaryHeight - cocoaFrame.maxY,
           width: cocoaFrame.width, height: cocoaFrame.height)
}

private func regionFrame(_ region: CGRect, in window: CGRect) -> CGRect {
    CGRect(x: window.minX + region.minX * window.width,
           y: window.minY + region.minY * window.height,
           width: region.width * window.width,
           height: region.height * window.height).intersection(window)
}

private func normalizedRegion(for area: CGRect, in window: CGRect) -> CGRect? {
    let clipped = area.intersection(window)
    guard !clipped.isNull, clipped.width >= 10, clipped.height >= 10 else { return nil }
    return CGRect(x: (clipped.minX - window.minX) / window.width,
                  y: (clipped.minY - window.minY) / window.height,
                  width: clipped.width / window.width,
                  height: clipped.height / window.height)
}

private func cameraCoverSymbols(manual: Bool, automatic: CoverSources.Status) -> [String] {
    (manual ? ["✊"] : []) + (automatic.isActive ? ["👤 \(automatic.detectedCount)"] : [])
}

private let ownerToleranceRange = 0.25...0.65
private let ownerToleranceKey = "sfaceOwnerTolerance"

private func ownerTolerance() -> Float {
    let saved = UserDefaults.standard.object(forKey: ownerToleranceKey) as? Double ?? 0.55
    return Float(min(ownerToleranceRange.upperBound, max(ownerToleranceRange.lowerBound, saved)))
}

private enum StartSensitivity: Int, CaseIterable {
    case strict, standard, sensitive

    static let preference = "automaticCoverStartSensitivity"
    static var current: Self {
        let value = UserDefaults.standard.object(forKey: preference) as? Int
        return value.flatMap(Self.init(rawValue:)) ?? .standard
    }

    var title: String {
        switch self {
        case .strict: return "엄격"
        case .standard: return "기본"
        case .sensitive: return "민감"
        }
    }

    var detail: String {
        switch self {
        case .strict: return "정면 위주 · 양쪽 눈"
        case .standard: return "좌우 약 25° · 양쪽 눈"
        case .sensitive: return "넓은 시작 각도 · 한쪽 눈 및 옆얼굴 보조"
        }
    }

    var start: (yaw: Double, pitch: Double, eyes: Int) {
        switch self {
        case .strict: return (18, 0.30, 2)
        case .standard: return (25, 0.38, 2)
        case .sensitive: return (45, 0.52, 1)
        }
    }
}

private enum ScreenDirection {
    case toward, withinHoldAngle, away, unknown

    init(yawDegrees: Double?, pitch: Double?, visibleEyes: Int, holdAngle: Double,
         sensitivity: StartSensitivity = .standard) {
        let start = sensitivity.start
        if let yawDegrees, abs(yawDegrees) > holdAngle { self = .away }
        else if let pitch, abs(pitch) > max(0.38, start.pitch) { self = .away }
        else if let yawDegrees, abs(yawDegrees) <= start.yaw, abs(pitch ?? 0) <= start.pitch,
                visibleEyes >= start.eyes { self = .toward }
        else if yawDegrees != nil, visibleEyes > 0 { self = .withinHoldAngle }
        else { self = .unknown }
    }
}

private let coverHoldAngleKey = "automaticCoverHoldAngle"
private let coverHoldAngleRange = 10.0...55.0

private func coverHoldAngle() -> Double {
    let saved = UserDefaults.standard.object(forKey: coverHoldAngleKey) as? Double ?? 35
    return min(coverHoldAngleRange.upperBound, max(coverHoldAngleRange.lowerBound, saved))
}

private let coverReleaseDelayKey = "automaticCoverReleaseDelay"
private let coverReleaseDelayRange = 0.0...10.0

private func coverReleaseDelay() -> CFTimeInterval {
    let saved = UserDefaults.standard.object(forKey: coverReleaseDelayKey) as? Double ?? 2.5
    return min(coverReleaseDelayRange.upperBound, max(coverReleaseDelayRange.lowerBound, saved))
}

private enum GazeDirection: CaseIterable {
    case left, behind, right

    static let preference = "gazeDirectionEnabled"

    static func enabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: preference) as? Bool ?? true
    }
}

// Keep individual locations until the display chooses between five arcs and three edges.
private enum GazeSector: Int, CaseIterable {
    case left, leftRear, behind, rightRear, right
    static let coarse: [Self] = [.left, .behind, .right]

    var title: String {
        switch self {
        case .left: "왼쪽"
        case .leftRear: "왼쪽 뒤"
        case .behind: "바로 뒤"
        case .rightRear: "오른쪽 뒤"
        case .right: "오른쪽"
        }
    }

    var edge: GazeDirection {
        switch self {
        case .left, .leftRear: .left
        case .behind: .behind
        case .rightRear, .right: .right
        }
    }

    static func grouped(_ sectors: [Self: CGFloat]) -> [GazeDirection: CGFloat] {
        Dictionary(sectors.map { ($0.key.edge, $0.value) }, uniquingKeysWith: min)
    }

    static func relativeToOwner(face: CGRect, owner: CGRect, mirrored: Bool, previous: Self? = nil) -> Self {
        // Split each visible side relative to the user's face, even when sitting off center.
        let dx = face.midX - owner.midX
        let center = max(0.05, owner.width / 2)
        guard abs(dx) > center else { return .behind }
        let left = mirrored ? dx < 0 : dx > 0
        let diagonal: Self = left ? .leftRear : .rightRear
        let lateral: Self = left ? .left : .right
        let visible = dx < 0 ? owner.midX : 1 - owner.midX
        let split = (visible + center) / 2
        let margin = min(0.015, max(0, visible - center) * 0.08)
        if let previous, (previous == diagonal || previous == lateral), abs(abs(dx) - split) < margin {
            return previous
        }
        return abs(dx) < split ? diagonal : lateral
    }
}

private struct GazeBlinkCadence: Equatable {
    static let steadyKey = "gazeKeepDirectionBorderOn"
    static let strengthKey = "gazeDistanceStrength"
    static let badgeStrengthKey = "gazeBadgeDistanceStrength"

    static func variesStrength(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: strengthKey) as? Bool ?? true
    }

    static func steady(in defaults: UserDefaults) -> Bool { defaults.bool(forKey: steadyKey) }

    private static let bands: [(limit: CGFloat, period: CFTimeInterval, opacity: Float)] = [
        (1.2, 0.38, 1), (2.5, 0.55, 0.87), (5, 0.85, 0.70), (9, 1.25, 0.53), (.infinity, 1.85, 0.38)
    ]

    static func band(for distance: CGFloat, keeping previous: Int?) -> Int {
        if let previous {
            // Distance estimates can fluctuate around a boundary. Keep the current rhythm there.
            let minimum = previous == 0 ? 0 : bands[previous - 1].limit * 0.92
            if distance >= minimum && distance <= bands[previous].limit * 1.08 { return previous }
        }
        return bands.firstIndex { distance < $0.limit } ?? bands.count - 1
    }

    static let percentRange = 10.0...100.0
    static let intervalRange = 0.35...3.0
    private static let key = "gazeDistanceLevels"
    private let levels: [String: Double]

    init(defaults: UserDefaults) {
        levels = defaults.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
    }

    static func rangeTitle(_ band: Int) -> String {
        let limits = bands.map { String(format: "%g", Double($0.limit)) }
        if band == 0 { return "\(limits[0])m 미만" }
        let minimum = "\(limits[band - 1])m 이상"
        return band == bands.count - 1 ? minimum : "\(minimum) \(limits[band])m 미만"
    }

    func period(for band: Int) -> CFTimeInterval {
        if let value = levels["period\(band)"], Self.intervalRange.contains(value) { return value }
        return Self.bands[band].period
    }

    func opacity(for band: Int, varies: Bool) -> Float {
        guard varies else { return 1 }
        if let value = levels["percent\(band)"], Self.percentRange.contains(value) { return Float(value / 100) }
        return Self.bands[band].opacity
    }

    func customized(_ band: Int) -> Bool {
        period(for: band) != Self.bands[band].period || opacity(for: band, varies: true) != Self.bands[band].opacity
    }

    static func save(_ band: Int, percent: Double? = nil, period: Double? = nil, in defaults: UserDefaults) {
        var saved = Self(defaults: defaults).levels
        if let percent, percentRange.contains(percent) { saved["percent\(band)"] = percent.rounded() }
        if let period, intervalRange.contains(period) { saved["period\(band)"] = (period * 100).rounded() / 100 }
        if percent == nil && period == nil {
            saved.removeValue(forKey: "percent\(band)")
            saved.removeValue(forKey: "period\(band)")
        }
        defaults.set(saved, forKey: key)
    }

    func apply(to layer: CALayer, distance: CGFloat?, previous: Int?, reduceMotion: Bool,
               variesStrength: Bool, preview: Bool = false) -> Int? {
        let band = distance.map { Self.band(for: $0, keeping: preview ? nil : previous) }
        let opacity = band.map { self.opacity(for: $0, varies: variesStrength) } ?? 0
        let duration = reduceMotion ? nil : band.map { period(for: $0) }
        let running = layer.animation(forKey: "directionBlink")
        guard layer.opacity != opacity || band != previous || duration != running?.duration else { return band }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = opacity
        layer.removeAnimation(forKey: "directionBlink")
        if let duration {
            let blink = CAKeyframeAnimation(keyPath: "opacity")
            blink.calculationMode = .discrete
            blink.values = [opacity, 0, opacity]
            blink.keyTimes = [0, 0.53, 1]
            blink.duration = duration
            // Keep blinking while a continuous slider changes the duration or peak opacity.
            let now = layer.convertTime(CACurrentMediaTime(), from: nil)
            blink.beginTime = now
            if let running, previous == band, running.duration > 0 {
                let elapsed = max(0, now - running.beginTime)
                let phase = elapsed.truncatingRemainder(dividingBy: running.duration) / running.duration
                blink.beginTime -= phase * duration
            }
            blink.repeatCount = .infinity
            layer.add(blink, forKey: "directionBlink")
        }
        CATransaction.commit()
        return band
    }
}

private struct CoverSources {
    struct Source {
        let box: CGRect
        let distantBand: Int?
        let direction: ScreenDirection
        let yawDegrees: Double?
        let meters: CGFloat
        let profile: Bool
        var lastSector: GazeSector?
        var releaseStartedAt: CFTimeInterval?
        var isHolding: Bool { releaseStartedAt != nil }
    }

    struct Status {
        var isActive = false
        var detectedCount = 0
        var sectorDistances: [GazeSector: CGFloat] = [:]
        var directionDistances: [GazeDirection: CGFloat] { GazeSector.grouped(sectorDistances) }
        var nearestDistance: CGFloat?
    }

    private(set) var active: [Source] = []
    mutating func status(owner: CGRect? = nil, mirrored: Bool = false) -> Status {
        var result = Status(isActive: !active.isEmpty)
        for index in active.indices where !active[index].isHolding {
            let source = active[index]
            result.detectedCount += 1
            result.nearestDistance = min(result.nearestDistance ?? .infinity, source.meters)
            guard let owner else { continue }
            let sector = GazeSector.relativeToOwner(face: source.box, owner: owner, mirrored: mirrored,
                                                   previous: source.lastSector)
            active[index].lastSector = sector
            result.sectorDistances[sector] = min(result.sectorDistances[sector] ?? .infinity, source.meters)
        }
        return result
    }

    mutating func update(_ faces: [CameraDebug.Face], reach: CGFloat, delay: CFTimeInterval,
                         scannedBand: Int? = nil, analyzedProfiles: Bool = true, now: CFTimeInterval) {
        for index in active.indices where !active[index].isHolding {
            let source = active[index]
            let stillReachable = source.meters <= reach
            let seen = faces.contains { sameFace($0.box, source.box) }
            // A skipped analysis has no evidence that this face turned away.
            if source.profile && !analyzedProfiles && stillReachable && !seen { continue }
            // A distant face can only disappear after an analysis pass covers its last known band.
            if let band = source.distantBand, let scannedBand, band != scannedBand,
               stillReachable, !seen {
                continue
            }
            active[index].releaseStartedAt = now
        }
        for face in faces where !face.owner && face.meters <= reach {
            let existing = active.firstIndex { sameFace($0.box, face.box) }
            guard face.direction == .toward || (face.direction == .withinHoldAngle && existing != nil) else { continue }
            let source = Source(box: face.box, distantBand: face.distantBand, direction: face.direction,
                                yawDegrees: face.yawDegrees, meters: face.meters, profile: face.profile,
                                lastSector: existing.flatMap { active[$0].lastSector })
            if let existing { active[existing] = source } else { active.append(source) }
        }
        active.removeAll { source in
            source.releaseStartedAt.map { now >= $0 + delay } ?? false
        }
    }
}

private func facesScreen(yaw: Double?, pitch: Double?, bothEyesVisible: Bool) -> Bool {
    if let yaw, abs(yaw) > 0.65 { return false }
    if let pitch, abs(pitch) > 0.65 { return false }
    return yaw != nil || pitch != nil || bothEyesVisible
}

// 고개를 돌려 얼굴 비교가 흔들릴 때 사용할 본인 얼굴 위치를 3초간 기억한다.
private struct OwnerTrack {
    private var face: CGRect?
    private var seen: CFTimeInterval = 0

    func recentFace(at now: CFTimeInterval) -> CGRect? { now - seen <= 3 ? face : nil }

    func overlaps(_ box: CGRect, now: CFTimeInterval) -> Bool {
        guard let face = recentFace(at: now),
              abs(box.midX - face.midX) <= max(0.12, face.width * 1.2) else { return false }
        return (0.65...1.55).contains(box.width / face.width) && sameFace(face, box)
    }
    mutating func mark(_ face: CGRect, now: CFTimeInterval) {
        self.face = face
        seen = now
    }
}

// 화면 속 크기로 거리를 어림한다(맥북 내장 카메라 화각 기준).
// ponytail: 외장·광각 카메라면 오차가 커진다. 필요해지면 본인 자리 거리로 보정값을 둔다.
private let approachRange = 0.5...30.0
private let assumedFaceWidth: CGFloat = 0.16
private let distantSearchThreshold: CGFloat = 6

private func faceMeters(_ width: CGFloat) -> CGFloat { width > 0 ? assumedFaceWidth / width : .infinity }
private func bodyMeters(_ span: CGFloat) -> CGFloat { span > 0 ? 0.25 / span : .infinity }
private func approachMeters() -> CGFloat {
    let saved = UserDefaults.standard.object(forKey: "approachMeters") as? Double ?? 1.3
    return CGFloat(min(approachRange.upperBound, max(approachRange.lowerBound, saved)))
}

private struct SeenFace {
    var boundingBox: CGRect
    var yaw: NSNumber?
    var pitch: NSNumber?
    var preciseYaw: Double? = nil
    var precisePitch: Double? = nil
    var visibleEyes: Int
    var recognitionPoints: [CGPoint]
    var distantBand: Int?

    var yawForDecision: Double? { preciseYaw ?? yaw?.doubleValue }
    var pitchForDecision: Double? { precisePitch ?? pitch?.doubleValue }
}

private func faceRecognitionPoints(_ landmarks: VNFaceLandmarks2D?, in box: CGRect) -> [CGPoint] {
    func center(_ region: VNFaceLandmarkRegion2D?) -> CGPoint? {
        guard let points = region?.normalizedPoints, !points.isEmpty else { return nil }
        let count = CGFloat(points.count)
        return CGPoint(x: points.reduce(0) { $0 + $1.x } / count, y: points.reduce(0) { $0 + $1.y } / count)
    }
    guard let landmarks, let leftEye = center(landmarks.leftEye), let rightEye = center(landmarks.rightEye),
          let nose = landmarks.noseCrest?.normalizedPoints.min(by: { $0.y < $1.y }),
          let lips = landmarks.outerLips?.normalizedPoints,
          let leftLip = lips.min(by: { $0.x < $1.x }), let rightLip = lips.max(by: { $0.x < $1.x }) else { return [] }
    // Vision labels anatomical sides, while the model takes points in image order.
    let eyes = [leftEye, rightEye].sorted { $0.x < $1.x }
    return (eyes + [nose, leftLip, rightLip]).map {
        CGPoint(x: box.minX + $0.x * box.width, y: box.minY + $0.y * box.height)
    }
}

private func sameFace(_ a: CGRect, _ b: CGRect) -> Bool {
    let overlap = a.intersection(b)
    guard !overlap.isNull else { return false }
    return overlap.width * overlap.height / min(a.width * a.height, b.width * b.height) > 0.4
}

private let standardFaceTiles = [(0.0, 0.0), (0.4, 0.0), (0.0, 0.4), (0.4, 0.4)].map {
    CGRect(x: $0.0, y: $0.1, width: 0.6, height: 0.6)
}
private let distantFaceBands = (0..<6).map { row in
    (0..<6).map { column in
        CGRect(x: CGFloat(column) * 0.16, y: CGFloat(row) * 0.16, width: 0.20, height: 0.20)
    }
}

// 원거리 설정에서는 프레임마다 여섯 줄 중 한 줄을 더 살펴 전체를 순회한다.
private func detectFaces(_ buffer: CVPixelBuffer, tiled: Bool = true, distantBand: Int? = nil) -> [SeenFace] {
    func convert(_ results: [VNFaceObservation]?, tile: CGRect, band: Int? = nil) -> [SeenFace] {
        (results ?? []).compactMap { face in
            let b = face.boundingBox
            // 영역 안쪽 경계에 걸려 잘린 얼굴은 다른 영역에서 온전히 잡히므로 버린다.
            let cut = (tile.minX > 0 && b.minX < 0.02) || (tile.maxX < 1 && b.maxX > 0.98) ||
                      (tile.minY > 0 && b.minY < 0.02) || (tile.maxY < 1 && b.maxY > 0.98)
            guard !cut else { return nil }
            let box = CGRect(x: tile.minX + b.minX * tile.width, y: tile.minY + b.minY * tile.height,
                             width: b.width * tile.width, height: b.height * tile.height)
            return SeenFace(boundingBox: box, yaw: face.yaw, pitch: face.pitch,
                            visibleEyes: (face.landmarks?.leftEye == nil ? 0 : 1) + (face.landmarks?.rightEye == nil ? 0 : 1),
                            recognitionPoints: faceRecognitionPoints(face.landmarks, in: box), distantBand: band)
        }
    }
    func landmarks(in handler: VNImageRequestHandler) -> [VNFaceObservation] {
        let request = VNDetectFaceLandmarksRequest()
        guard (try? handler.perform([request])) != nil else { return [] }
        return request.results ?? []
    }
    func poseObservations(in handler: VNImageRequestHandler) -> [VNFaceObservation] {
        // Vision's standalone landmark request still supplies binned angles.
        let request = VNDetectFaceRectanglesRequest()
        request.revision = VNDetectFaceRectanglesRequestRevision3
        guard (try? handler.perform([request])) != nil else { return [] }
        return request.results ?? []
    }
    // Keep landmark geometry for SFace and retain small, distant faces found by the existing detector.
    let minPoseWidth = 36 / CGFloat(CVPixelBufferGetWidth(buffer))
    func refine(_ faces: [SeenFace], using poses: [SeenFace]) -> [SeenFace] {
        faces.map { face in
            guard face.boundingBox.width >= minPoseWidth,
                  let pose = poses.filter({ sameFace($0.boundingBox, face.boundingBox) }).min(by: {
                      hypot($0.boundingBox.midX - face.boundingBox.midX, $0.boundingBox.midY - face.boundingBox.midY) <
                      hypot($1.boundingBox.midX - face.boundingBox.midX, $1.boundingBox.midY - face.boundingBox.midY)
                  }) else { return face }
            var refined = face
            refined.preciseYaw = pose.yaw?.doubleValue
            refined.precisePitch = pose.pitch?.doubleValue
            return refined
        }
    }
    let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
    let fullLandmarks = convert(landmarks(in: VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)), tile: frame)
    // Sharing the handler reuses the landmark request's binned face observations.
    let fullPoses = convert(poseObservations(in: VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)), tile: frame)
    var faces = refine(fullLandmarks.isEmpty ? fullPoses : fullLandmarks, using: fullPoses)
    guard tiled else { return faces }
    let image = CIImage(cvPixelBuffer: buffer)
    let tiles = standardFaceTiles + (distantBand.map { distantFaceBands[$0] } ?? [])
    let minWidth = distantBand == nil ? 0.025 : assumedFaceWidth / CGFloat(approachRange.upperBound)
    for (index, tile) in tiles.enumerated() {
        let crop = CGRect(x: image.extent.minX + tile.minX * image.extent.width,
                          y: image.extent.minY + tile.minY * image.extent.height,
                          width: tile.width * image.extent.width, height: tile.height * image.extent.height)
        let cropped = image.cropped(to: crop)
        let handler = VNImageRequestHandler(ciImage: cropped, orientation: .up)
        let band = index < standardFaceTiles.count ? nil : distantBand
        let extra = convert(landmarks(in: handler), tile: tile, band: band).filter { face in
            face.boundingBox.width >= minWidth && !faces.contains { sameFace($0.boundingBox, face.boundingBox) }
        }
        let poses = extra.contains { $0.boundingBox.width >= minPoseWidth }
            ? convert(poseObservations(in: VNImageRequestHandler(ciImage: cropped, orientation: .up)), tile: tile, band: band) : []
        faces += refine(extra, using: poses)
    }
    return faces
}

// 손가락 끝이 손목에서 손가락 뿌리만큼(또는 더 가까이) 모여 있으면 주먹으로 본다.
private func isFist(_ fingers: [(tip: CGFloat, base: CGFloat)]) -> Bool {
    fingers.filter { $0.base > 0.02 && $0.tip <= $0.base * 1.25 }.count >= 3
}

// 같은 손 모양을 1초 이상 보이면 true를 한 번 돌려준다. 모양을 바꿨다가 다시 해야 또 반응한다.
private struct HandHold {
    private var start: CFTimeInterval?
    private var fired = false
    private var lastFist: CFTimeInterval = -100
    var progress: Double = 0

    mutating func update(fist: Bool, now: CFTimeInterval) -> Bool {
        if now - lastFist > 0.4 {
            start = nil
            fired = false
            progress = 0
        }
        guard fist else { return false }
        lastFist = now
        if start == nil { start = now }
        guard let start else { return false }
        progress = min(1, (now - start) / 1.0)
        guard !fired, now - start >= 1.0 else { return false }
        fired = true
        return true
    }
}

// 내 손 판정 순서:
// 1) 내 몸 뼈대의 손목과 겹치면 내 손.
// 2) 다른 사람 몸 뼈대의 손목과 겹치면 남의 손.
// 3) 팔이 안 보여 손목이 안 잡힌 경우: 내 얼굴 가까이에 있고 내 얼굴 크기에 맞게 크게 찍힌 손만 내 손.
// 다른 사람 얼굴이 내 얼굴보다 이 손에 더 가까우면 항상 남의 손. 좌표는 가로 기준 길이로 맞춘 값을 쓴다.
private func isOwnerHand(wrist: CGPoint, size: CGFloat, owner: CGRect?,
                         ownerWrists: [CGPoint], otherWrists: [CGPoint], otherFaces: [CGRect]) -> Bool {
    guard let owner, owner.width > 0.01, size >= owner.width * 0.4 else { return false }
    let toMe = hypot(wrist.x - owner.midX, wrist.y - owner.midY) / owner.width
    if otherFaces.contains(where: { hypot(wrist.x - $0.midX, wrist.y - $0.midY) / max($0.width, 0.01) < toMe }) { return false }
    func gap(_ p: CGPoint) -> CGFloat { hypot(p.x - wrist.x, p.y - wrist.y) }
    let reach = owner.width * 0.9
    let mine = ownerWrists.map(gap).min() ?? .greatestFiniteMagnitude
    let theirs = otherWrists.map(gap).min() ?? .greatestFiniteMagnitude
    if mine <= reach && mine <= theirs { return true }
    if theirs <= reach { return false }
    // ponytail: 팔이 안 보이면 얼굴 거리·손 크기로만 본다. 옆에 붙어 앉은 사람 손은 여기서 통과할 수 있다.
    return abs(wrist.x - owner.midX) <= owner.width * 2.5 && wrist.y <= owner.maxY + owner.height * 1.5
}

private func isOpenHand(_ fingers: [(tip: CGFloat, base: CGFloat)]) -> Bool {
    fingers.filter { $0.base > 0.02 && $0.tip >= $0.base * 1.6 }.count >= 3
}

private struct Torso {
    let left: CGPoint
    let right: CGPoint

    init(left: CGPoint, right: CGPoint) {
        self.left = left
        self.right = right
    }

    init?(_ pose: VNHumanBodyPoseObservation, minimumConfidence: VNConfidence = 0.2) {
        guard let left = try? pose.recognizedPoint(.leftShoulder), left.confidence >= minimumConfidence,
              let right = try? pose.recognizedPoint(.rightShoulder), right.confidence >= minimumConfidence else { return nil }
        self.init(left: left.location, right: right.location)
    }

    var span: CGFloat { abs(left.x - right.x) }
    var center: CGPoint {
        CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
    }
}

// A fallback needs two clear shoulders and a neck, even when the face is hidden.
private func previewTorso(_ pose: VNHumanBodyPoseObservation) -> Torso? {
    guard let torso = Torso(pose, minimumConfidence: 0.45),
          let neck = try? pose.recognizedPoint(.neck), neck.confidence >= 0.45 else { return nil }
    return torso
}

private let bodyPreviewRows = [0.0, 0.29, 0.58].map { y in
    [0.0, 0.29, 0.58].map { x in CGRect(x: x, y: y, width: 0.42, height: 0.42) }
}

private func tiledPreviewTorsos(_ image: CIImage, row: Int) -> [Torso] {
    bodyPreviewRows[row].flatMap { tile -> [Torso] in
        let extent = image.extent
        let crop = CGRect(x: extent.minX + tile.minX * extent.width, y: extent.minY + tile.minY * extent.height,
                          width: tile.width * extent.width, height: tile.height * extent.height)
        let request = VNDetectHumanBodyPoseRequest()
        let handler = VNImageRequestHandler(ciImage: image.cropped(to: crop), orientation: .up)
        guard (try? handler.perform([request])) != nil else { return [] }
        return (request.results ?? []).compactMap { pose in
            guard let torso = previewTorso(pose), (0.008...0.095).contains(torso.span * tile.width),
                  (0.04...0.96).contains(torso.center.x), (0.04...0.96).contains(torso.center.y) else { return nil }
            func inFrame(_ point: CGPoint) -> CGPoint {
                CGPoint(x: tile.minX + point.x * tile.width, y: tile.minY + point.y * tile.height)
            }
            return Torso(left: inFrame(torso.left), right: inFrame(torso.right))
        }
    }
}

private func previewBodies(rectangles: [CGRect], poses: [VNHumanBodyPoseObservation], tiledTorsos: [Torso],
                           faces: [CGRect], aspect: CGFloat) -> [CameraDebug.Body] {
    let torsos = poses.compactMap { Torso($0) } + tiledTorsos
    let fallbackTorsos = poses.compactMap(previewTorso) + tiledTorsos
    return previewBodies(rectangles: rectangles, torsos: torsos, fallbackTorsos: fallbackTorsos,
                         faces: faces, aspect: aspect)
}

private func previewBodies(rectangles: [CGRect], torsos: [Torso], fallbackTorsos: [Torso],
                           faces: [CGRect], aspect: CGFloat) -> [CameraDebug.Body] {
    func hasFace(_ box: CGRect) -> Bool {
        faces.contains { face in
            (0.13...0.85).contains(face.width / box.width) &&
                abs(face.midX - box.midX) <= box.width * 0.35 &&
                (box.minY + box.height * 0.5...box.maxY + box.height * 0.14).contains(face.midY)
        }
    }
    func matches(_ torso: Torso, _ box: CGRect) -> Bool {
        (0.22...1.15).contains(torso.span / box.width) && box.contains(torso.center) &&
            torso.center.y >= box.minY + box.height * 0.42
    }
    var bodies = rectangles.filter { !hasFace($0) }.map { box in
        let torso = torsos.filter { matches($0, box) }.min {
            abs($0.center.x - box.midX) < abs($1.center.x - box.midX)
        }
        return CameraDebug.Body(box: box, meters: torso.map { bodyMeters($0.span) })
    }
    var represented = rectangles
    for torso in fallbackTorsos {
        let vertical = torso.span * aspect
        guard torso.span >= 0.008, abs(torso.left.y - torso.right.y) <= vertical * 0.65,
              !represented.contains(where: { matches(torso, $0) }) else { continue }
        let shoulder = torso.center
        let box = CGRect(x: shoulder.x - torso.span * 0.8, y: shoulder.y - vertical * 1.5,
                         width: torso.span * 1.6, height: vertical * 2.65)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !box.isEmpty, !hasFace(box) else { continue }
        represented.append(box)
        bodies.append(.init(box: box, meters: bodyMeters(torso.span)))
    }
    return bodies
}

private func inwardProfileBox(nose: CGPoint, eye: CGPoint, ear: CGPoint, aspect: CGFloat) -> CGRect? {
    let span = abs(nose.x - ear.x)
    guard span >= 0.008, abs(nose.x - 0.5) >= 0.12,
          (nose.x - 0.5) * (nose.x - ear.x) < 0,
          (eye.x - nose.x) * (ear.x - eye.x) > 0,
          eye.y >= nose.y, (eye.y - nose.y) / aspect <= span,
          abs(eye.y - ear.y) / aspect <= span / 2 else { return nil }
    let height = span * aspect * 1.65
    return CGRect(x: min(nose.x, ear.x) - span * 0.15, y: eye.y - height * 0.48,
                  width: span * 1.3, height: height).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
}

private func profileCandidate(_ pose: VNHumanBodyPoseObservation, aspect: CGFloat) -> CameraDebug.Face? {
    func joint(_ key: VNHumanBodyPoseObservation.JointName, minimum: Float) -> CGPoint? {
        guard let point = try? pose.recognizedPoint(key), point.confidence >= minimum else { return nil }
        return point.location
    }
    guard let torso = Torso(pose), let nose = joint(.nose, minimum: 0.55) else { return nil }
    let left = joint(.leftEye, minimum: 0.60), right = joint(.rightEye, minimum: 0.60)
    let eyeAndEar: (CGPoint, CGPoint)
    if let left, right == nil, let ear = joint(.leftEar, minimum: 0.65) { eyeAndEar = (left, ear) }
    else if let right, left == nil, let ear = joint(.rightEar, minimum: 0.65) { eyeAndEar = (right, ear) }
    else { return nil }
    guard let box = inwardProfileBox(nose: nose, eye: eyeAndEar.0, ear: eyeAndEar.1, aspect: aspect) else { return nil }
    return .init(box: box, distance: nil, match: nil, direction: .toward, meters: bodyMeters(torso.span), profile: true)
}

private func subtract(_ source: CGRect, by obstacle: CGRect) -> [CGRect] {
    let overlap = source.intersection(obstacle)
    if overlap.isNull { return [source] }
    var remaining: [CGRect] = []
    if overlap.minY > source.minY {
        remaining.append(CGRect(x: source.minX, y: source.minY, width: source.width, height: overlap.minY - source.minY))
    }
    if overlap.maxY < source.maxY {
        remaining.append(CGRect(x: source.minX, y: overlap.maxY, width: source.width, height: source.maxY - overlap.maxY))
    }
    if overlap.minX > source.minX {
        remaining.append(CGRect(x: source.minX, y: overlap.minY, width: overlap.minX - source.minX, height: overlap.height))
    }
    if overlap.maxX < source.maxX {
        remaining.append(CGRect(x: overlap.maxX, y: overlap.minY, width: source.maxX - overlap.maxX, height: overlap.height))
    }
    return remaining
}

private struct Edges: OptionSet {
    let rawValue: Int
    static let left = Edges(rawValue: 1)
    static let right = Edges(rawValue: 2)
    static let top = Edges(rawValue: 4)
    static let bottom = Edges(rawValue: 8)
}

private func editedFrame(_ start: CGRect, dx: CGFloat, dy: CGFloat, edges: Edges) -> CGRect {
    var frame = start
    if edges.isEmpty {
        frame.origin.x += dx
        frame.origin.y += dy
        return frame
    }
    let minWidth: CGFloat = 120, minHeight: CGFloat = 60
    if edges.contains(.left) {
        let width = max(minWidth, start.width - dx)
        frame.origin.x = start.minX + start.width - width
        frame.size.width = width
    }
    if edges.contains(.right) { frame.size.width = max(minWidth, start.width + dx) }
    if edges.contains(.bottom) {
        let height = max(minHeight, start.height - dy)
        frame.origin.y = start.minY + start.height - height
        frame.size.height = height
    }
    if edges.contains(.top) { frame.size.height = max(minHeight, start.height + dy) }
    return frame
}

private final class TintView: NSView {
    var color: NSColor = .black { didSet { needsDisplay = true } }
    var opacity: CGFloat = 0.35 { didSet { needsDisplay = true } }
    var spotlight = false { didSet { needsDisplay = true } }
    var cameraIndicators: [String] = [] { didSet { if cameraIndicators != oldValue { needsDisplay = true } } }
    var spotlightRadius: CGFloat = 70 { didSet { needsDisplay = true } }
    var border = false { didSet { needsDisplay = true } }
    var cornerRadius: CGFloat = 0 { didSet { needsDisplay = true } }
    var editing = false { didSet { needsDisplay = true; window?.invalidateCursorRects(for: self) } }
    var onEditFrameChange: (() -> Void)?
    private var dragEdges: Edges = []
    private var dragStart: (mouse: NSPoint, frame: NSRect)?
    var pointer: NSPoint = .zero {
        didSet {
            guard spotlight, abs(pointer.x - oldValue.x) + abs(pointer.y - oldValue.y) > 1 else { return }
            let radius = spotlightRadius + 3
            let oldCircle = CGRect(x: oldValue.x - radius, y: oldValue.y - radius,
                                   width: radius * 2, height: radius * 2)
            let newCircle = CGRect(x: pointer.x - radius, y: pointer.y - radius,
                                   width: radius * 2, height: radius * 2)
            setNeedsDisplay(oldCircle.union(newCircle))
        }
    }
    var visibleRects: [CGRect]? { didSet { needsDisplay = true } }
    var pipContent: CGRect? { didSet { if oldValue != pipContent { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        if cornerRadius > 0 {
            NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).addClip()
        }
        if let visibleRects {
            let clip = NSBezierPath()
            for rect in visibleRects { clip.appendRect(rect) }
            clip.addClip()
        }
        color.withAlphaComponent(editing ? min(opacity, 0.3) : opacity).setFill()
        if spotlight && bounds.contains(pointer) {
            let path = NSBezierPath(rect: bounds)
            path.appendOval(in: NSRect(x: pointer.x - spotlightRadius, y: pointer.y - spotlightRadius,
                                       width: spotlightRadius * 2, height: spotlightRadius * 2))
            path.windingRule = .evenOdd
            path.fill()
        } else {
            bounds.fill()
        }
        // Chrome draws a black keyline just outside its window. Only that strip
        // stays opaque when the user lowers the opacity of the video overlay.
        if let pipContent, !editing, opacity < 1 {
            let rim = NSBezierPath(rect: bounds)
            rim.appendRect(pipContent)
            rim.windingRule = .evenOdd
            color.withAlphaComponent(1).setFill()
            rim.fill()
        }
        if border {
            color.withAlphaComponent(0.8).setStroke()
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2),
                                    xRadius: max(0, cornerRadius - 2), yRadius: max(0, cornerRadius - 2))
            path.lineWidth = 3
            path.stroke()
        }
        if !editing {
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                                                             .foregroundColor: NSColor.white]
            let indicatorBounds = pipContent ?? bounds
            var right = indicatorBounds.maxX - 6
            for symbol in cameraIndicators.reversed() {
                let text = symbol as NSString
                let size = text.size(withAttributes: attributes)
                let width = max(24, ceil(size.width) + 10)
                let badge = CGRect(x: right - width, y: indicatorBounds.maxY - 30, width: width, height: 24)
                right = badge.minX - 4
                guard bounds.contains(badge), visibleRects?.contains(where: { $0.contains(badge) }) ?? true else { continue }
                let path = NSBezierPath(roundedRect: badge, xRadius: 7, yRadius: 7)
                NSColor.black.withAlphaComponent(0.60).setFill()
                path.fill()
                text.draw(at: CGPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2),
                          withAttributes: attributes)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        if editing { drawEditingOverlay() }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func edges(at point: NSPoint) -> Edges {
        let grab: CGFloat = 14
        var result: Edges = []
        if point.x <= grab { result.insert(.left) }
        if point.x >= bounds.maxX - grab { result.insert(.right) }
        if point.y <= grab { result.insert(.bottom) }
        if point.y >= bounds.maxY - grab { result.insert(.top) }
        return result
    }

    override func mouseDown(with event: NSEvent) {
        guard editing, let window else { return super.mouseDown(with: event) }
        dragEdges = edges(at: convert(event.locationInWindow, from: nil))
        dragStart = (NSEvent.mouseLocation, window.frame)
    }

    override func mouseDragged(with event: NSEvent) {
        guard editing, let window, let start = dragStart else { return }
        let mouse = NSEvent.mouseLocation
        window.setFrame(editedFrame(start.frame, dx: mouse.x - start.mouse.x, dy: mouse.y - start.mouse.y,
                                    edges: dragEdges), display: true)
        onEditFrameChange?()
    }

    override func resetCursorRects() {
        guard editing else { return }
        let grab: CGFloat = 14
        let b = bounds
        addCursorRect(b.insetBy(dx: grab, dy: grab), cursor: .openHand)
        addCursorRect(NSRect(x: grab, y: 0, width: max(0, b.width - 2 * grab), height: grab), cursor: .resizeUpDown)
        addCursorRect(NSRect(x: grab, y: b.maxY - grab, width: max(0, b.width - 2 * grab), height: grab), cursor: .resizeUpDown)
        addCursorRect(NSRect(x: 0, y: grab, width: grab, height: max(0, b.height - 2 * grab)), cursor: .resizeLeftRight)
        addCursorRect(NSRect(x: b.maxX - grab, y: grab, width: grab, height: max(0, b.height - 2 * grab)), cursor: .resizeLeftRight)
        let corners: [(CGFloat, CGFloat)] = [(0, 0), (b.maxX - grab, 0), (0, b.maxY - grab), (b.maxX - grab, b.maxY - grab)]
        for (x, y) in corners { addCursorRect(NSRect(x: x, y: y, width: grab, height: grab), cursor: .crosshair) }
    }

    private func drawEditingOverlay() {
        let accent = NSColor.systemBlue
        accent.setStroke()
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5),
                                   xRadius: max(0, cornerRadius - 1.5), yRadius: max(0, cornerRadius - 1.5))
        outline.lineWidth = 3
        outline.stroke()
        let inset: CGFloat = 8
        let xs = [bounds.minX + inset, bounds.midX, bounds.maxX - inset]
        let ys = [bounds.minY + inset, bounds.midY, bounds.maxY - inset]
        for (column, x) in xs.enumerated() {
            for (row, y) in ys.enumerated() where !(column == 1 && row == 1) {
                let dot = NSBezierPath(ovalIn: CGRect(x: x - 6, y: y - 6, width: 12, height: 12))
                NSColor.white.setFill()
                dot.fill()
                dot.lineWidth = 2
                dot.stroke()
            }
        }
        guard bounds.width >= 280, bounds.height >= 90 else { return }
        let hint = NSAttributedString(string: "끌어서 이동 · 가장자리를 당겨 크기 조절", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white])
        let size = hint.size()
        let pill = CGRect(x: bounds.midX - size.width / 2 - 14, y: bounds.midY - size.height / 2 - 7,
                          width: size.width + 28, height: size.height + 14)
        NSColor(calibratedWhite: 0, alpha: 0.7).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        hint.draw(at: CGPoint(x: pill.minX + 14, y: pill.minY + 7))
    }
}

private final class ChipButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private func chip(_ title: String, symbol: String, fill: NSColor, tip: String,
                  target: AnyObject, action: Selector) -> ChipButton {
    let button = ChipButton()
    button.isBordered = false
    button.wantsLayer = true
    button.layer?.cornerRadius = 8
    button.layer?.backgroundColor = fill.cgColor
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
        .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
    button.imagePosition = .imageLeading
    button.imageHugsTitle = true
    button.alignment = .center
    button.contentTintColor = .white
    button.attributedTitle = NSAttributedString(string: " " + title, attributes: [
        .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white])
    button.toolTip = tip
    button.target = target
    button.action = action
    return button
}

private final class EditPanel: NSPanel {
    var onReturn: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onReturn?() }
    }
}

private final class Mask: NSObject, NSWindowDelegate {
    enum Target: Equatable {
        case mirror
        case chromePiP
        case window(Int)
        case floating
    }

    let target: Target
    let panel: NSPanel
    let tint = TintView()
    weak var owner: ShadeApp?
    var anchorFrame: CGRect?
    var controlOccluders: [CGRect] = []
    var name: String
    var enabled = true
    var opacity: CGFloat = 0.35 { didSet { updateOpacity() } }
    var privacyBoost: CGFloat = 0 { didSet { updateOpacity() } }
    var cameraTrackingEnabled = false
    var color: NSColor = .black { didSet { updateOpacity() } }
    var spotlight = false { didSet { updateOpacity() } }
    var spotlightRadius: CGFloat = 70 { didSet { tint.spotlightRadius = spotlightRadius } }
    var border = false { didSet { tint.border = border } }
    var cornerRadius: CGFloat = 0 { didSet { tint.cornerRadius = cornerRadius } }
    var contentOnly = false
    var coversPiPShadow = false
    var coversPiPOutline: Bool {
        target == .chromePiP && !contentOnly && customRegion == nil && !editing && cornerRadius == 0
    }
    var fullyCoversPiP: Bool {
        coversPiPOutline && tint.opacity >= 1 && !border
    }
    func piPCoverFrame(_ frame: CGRect) -> CGRect {
        guard coversPiPOutline else { return frame }
        if coversPiPShadow && fullyCoversPiP {
            return frame.insetBy(dx: -24, dy: -24).offsetBy(dx: 0, dy: 6)
        }
        // NSPanel origins round to whole points even on Retina displays.
        return frame.insetBy(dx: -1, dy: -1)
    }
    var topInset: CGFloat = 40
    var customRegion: CGRect? {
        didSet {
            // Finishing an edit without cropping must preserve full-window behavior.
            if target == .chromePiP, customRegion == CGRect(x: 0, y: 0, width: 1, height: 1) {
                customRegion = nil
                contentOnly = false
            }
        }
    }
    var controlFrame: CGRect { customRegion == nil ? anchorFrame ?? panel.frame : panel.frame }
    var editing = false
    var clickThrough = true { didSet { panel.ignoresMouseEvents = clickThrough && !editing } }
    var visibleRects: [CGRect]? {
        didSet {
            if visibleRects == oldValue { return }
            tint.visibleRects = visibleRects
        }
    }

    init(target: Target, name: String, frame: CGRect = CGRect(x: 240, y: 240, width: 300, height: 220)) {
        self.target = target
        self.name = name
        panel = EditPanel(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.delegate = self
        tint.opacity = opacity
        tint.spotlightRadius = spotlightRadius
        tint.frame = panel.contentView?.bounds ?? frame
        tint.autoresizingMask = [.width, .height]
        panel.contentView = tint
        if let key = savedColorKey, let rgb = UserDefaults.standard.array(forKey: key) as? [Double],
           rgb.count == 3, rgb.allSatisfy({ (0...1).contains($0) }) {
            color = NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
            tint.color = color
        }
        tint.onEditFrameChange = { [weak self] in self?.syncEditToolbar() }
        (panel as? EditPanel)?.onReturn = { [weak self] in self?.finishEditing() }
    }

    var savedColorKey: String? {
        switch target {
        case .mirror: return "mirrorBackgroundColor"
        case .chromePiP: return "chromePiPBackgroundColor"
        case .window, .floating: return nil
        }
    }

    private func updateOpacity() {
        tint.opacity = min(1, opacity + (1 - opacity) * privacyBoost)
        tint.color = color
        tint.spotlight = privacyBoost == 0 && spotlight
    }

    func setEditing(_ value: Bool) {
        guard editing != value else { return }
        editing = value
        tint.editing = value
        if value { visibleRects = nil } else { editToolbar.orderOut(nil) }
        panel.ignoresMouseEvents = clickThrough && !value
        panel.orderFrontRegardless()
        syncEditToolbar()
    }

    func syncEditToolbar() {
        guard editing else { return }
        guard panel.isVisible else { editToolbar.orderOut(nil); return }
        let size = editToolbar.frame.size
        let frame = panel.frame
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? frame
        let x = min(max(frame.maxX - size.width, visible.minX + 4), visible.maxX - size.width - 4)
        let y = frame.maxY + size.height + 8 <= visible.maxY ? frame.maxY + 8 : frame.maxY - size.height - 8
        editToolbar.setFrameOrigin(CGPoint(x: x, y: y))
        if !editToolbar.isVisible { editToolbar.orderFrontRegardless() }
    }

    private lazy var editToolbar: NSPanel = {
        let toolbar = ControlPanel(contentRect: NSRect(x: 0, y: 0, width: 250, height: 30),
                                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        toolbar.level = .statusBar
        toolbar.isOpaque = false
        toolbar.backgroundColor = .clear
        toolbar.hasShadow = false
        toolbar.hidesOnDeactivate = false
        toolbar.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 250, height: 30))
        let remove = chip("삭제", symbol: "trash", fill: NSColor.systemRed.withAlphaComponent(0.92),
                          tip: "이 가리개 삭제", target: self, action: #selector(deleteSelf))
        let settings = chip("설정", symbol: "gearshape", fill: NSColor(calibratedWhite: 0.16, alpha: 0.96),
                            tip: "불투명도·배경색 등 설정", target: self, action: #selector(showSettings(_:)))
        let done = chip("고정", symbol: "checkmark", fill: NSColor.systemGreen,
                        tip: "이 영역으로 고정 (Return)", target: self, action: #selector(finishEditing))
        remove.frame = NSRect(x: 4, y: 2, width: 66, height: 26)
        settings.frame = NSRect(x: 100, y: 2, width: 66, height: 26)
        done.frame = NSRect(x: 174, y: 2, width: 72, height: 26)
        for button in [remove, settings, done] { view.addSubview(button) }
        toolbar.contentView = view
        return toolbar
    }()

    @objc private func deleteSelf() { owner?.deleteMask(self) }
    @objc private func showSettings(_ sender: NSButton) { owner?.showSettings(for: self, at: sender) }
    @objc private func finishEditing() { owner?.finishEditing(self) }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        owner?.deleteMask(self)
        return false
    }
}

private struct FaceEmbedding {
    let values: [Float]

    init?(_ values: [Float]) {
        guard values.count == 128 else { return nil }
        let length = sqrt(values.reduce(Float.zero) { $0 + $1 * $1 })
        guard length.isFinite, length > 0 else { return nil }
        self.values = values.map { $0 / length }
    }

    func distance(to other: FaceEmbedding) -> Float {
        let similarity = zip(values, other.values).reduce(Float.zero) { $0 + $1.0 * $1.1 }
        return 1 - min(1, max(-1, similarity))
    }
}

private final class SFace {
    private static let size = 112
    // OpenCV's five-point template, converted to Core Image's bottom-left origin.
    private static let landmarks = [(38.2946, 51.6963), (73.5318, 51.5014), (56.0252, 71.7366),
                                    (41.5493, 92.3655), (70.7299, 92.2041)].map {
        CGPoint(x: $0.0, y: CGFloat(size) - $0.1)
    }
    private let model: MLModel
    private let input: CVPixelBuffer
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init?() {
        guard let url = Bundle.main.url(forResource: "SFace", withExtension: "mlmodelc"),
              let model = try? MLModel(contentsOf: url) else { return nil }
        var buffer: CVPixelBuffer?
        let properties = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, Self.size, Self.size, kCVPixelFormatType_32BGRA, properties, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        self.model = model
        input = buffer
    }

    static func alignment(_ points: [CGPoint]) -> CGAffineTransform? {
        guard points.count == landmarks.count,
              hypot(points[0].x - points[1].x, points[0].y - points[1].y) >= 8 else { return nil }
        let sourceX = points.reduce(0) { $0 + $1.x } / 5
        let sourceY = points.reduce(0) { $0 + $1.y } / 5
        let targetX = landmarks.reduce(0) { $0 + $1.x } / 5
        let targetY = landmarks.reduce(0) { $0 + $1.y } / 5
        var variance: CGFloat = 0
        var dot: CGFloat = 0
        var cross: CGFloat = 0
        for (source, target) in zip(points, landmarks) {
            let x = source.x - sourceX, y = source.y - sourceY
            let u = target.x - targetX, v = target.y - targetY
            variance += x * x + y * y
            dot += x * u + y * v
            cross += x * v - y * u
        }
        guard variance.isFinite, variance > 0 else { return nil }
        let a = dot / variance, b = cross / variance
        return CGAffineTransform(a: a, b: b, c: -b, d: a,
                                 tx: targetX - a * sourceX + b * sourceY, ty: targetY - b * sourceX - a * sourceY)
    }

    func embedding(for face: SeenFace, in buffer: CVPixelBuffer) -> FaceEmbedding? {
        let width = CGFloat(CVPixelBufferGetWidth(buffer)), height = CGFloat(CVPixelBufferGetHeight(buffer))
        guard let transform = Self.alignment(face.recognitionPoints.map { CGPoint(x: $0.x * width, y: $0.y * height) }) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: Self.size, height: Self.size)
        let image = CIImage(cvPixelBuffer: buffer).transformed(by: transform)
            .composited(over: CIImage(color: .black)).cropped(to: bounds)
        context.render(image, to: input, bounds: bounds, colorSpace: colorSpace)
        guard let features = try? MLDictionaryFeatureProvider(dictionary: ["face": MLFeatureValue(pixelBuffer: input)]),
              let prediction = try? model.prediction(from: features),
              let output = prediction.featureValue(for: "embedding")?.multiArrayValue else { return nil }
        return FaceEmbedding((0..<output.count).map { output[$0].floatValue })
    }
}

private enum OwnerFaceStore {
    private static let service = "local.hwangsoonhwan.windowshade.owner-face"
    private static let account = "owner-sface-2021dec"

    private static func query(for account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func load() -> FaceEmbedding? {
        var lookup = query(for: account)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let values = try? JSONDecoder().decode([Float].self, from: data) else { return nil }
        return FaceEmbedding(values)
    }

    static func save(_ embedding: FaceEmbedding) -> Bool {
        guard let data = try? JSONEncoder().encode(embedding.values) else { return false }
        let query = query(for: account)
        let update = [kSecValueData as String: data]
        let result = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if result == errSecSuccess { return true }
        guard result == errSecItemNotFound else { return false }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "창 가리개 본인 얼굴 특징 (SFace)"
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static var hasLegacyRegistration: Bool {
        SecItemCopyMatching(query(for: "owner") as CFDictionary, nil) == errSecSuccess
    }

    static func clear() -> Bool {
        let legacy = SecItemDelete(query(for: "owner") as CFDictionary)
        guard legacy == errSecSuccess || legacy == errSecItemNotFound else { return false }
        let result = SecItemDelete(query(for: account) as CFDictionary)
        return result == errSecSuccess || result == errSecItemNotFound
    }
}

// 미리보기 창에 보여줄 프레임별 분석 결과.
private enum OwnerMatch: String {
    case face = "얼굴", position = "위치 보조"

    static func score(_ distance: Float, tolerance: Float, overlapsOwner: Bool) -> Self? {
        if distance <= tolerance { return .face }
        return overlapsOwner && distance <= tolerance + 0.10 ? .position : nil
    }
}

private struct CameraDebug {
    struct Face {
        var box: CGRect
        var distance: Float?
        var match: OwnerMatch?
        var direction: ScreenDirection
        var meters: CGFloat
        var distantBand: Int? = nil
        var yawDegrees: Double? = nil
        var pitchDegrees: Double? = nil
        var eyesForStartMissing = false
        var profile = false
        var owner: Bool { match != nil }
        var ownerAngles: String {
            let horizontal = yawDegrees.map { String(format: "%.0f°", $0) } ?? "—"
            let vertical = pitchDegrees.map { String(format: "%.0f°", $0) } ?? "—"
            return "좌우 \(horizontal) · 상하 \(vertical)"
        }
    }
    struct Body { var box: CGRect; var meters: CGFloat? }
    struct Hand { var point: CGPoint; var fist: Bool?; var mine: Bool }
    var faces: [Face]
    var bodies: [Body]
    var hands: [Hand]
    var gestureProgress: Double
    var sources: [CoverSources.Source]
    var reach: CGFloat
    var time: CFTimeInterval
    var frameSize: CGSize
}

private final class CameraGuard: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    var captureSession: AVCaptureSession { session }
    var onDebug: ((CameraDebug) -> Void)? {
        didSet {
            let isOpen = onDebug != nil
            analysisQueue.async { [weak self] in
                self?.previewOpen = isOpen
                if !isOpen { self?.tiledBodyRows.removeAll() }
            }
        }
    }
    var onGesture: (() -> Void)?
    var manualBlack = false
    private var gesturesRequested = false
    private var analyzeGestures = false
    private var fistHold = HandHold()
    private var palmHold = HandHold()
    private var ownerTrack = OwnerTrack()
    private var lastBodies: [CameraDebug.Body] = []
    private let analysisQueue = DispatchQueue(label: "local.windowshade.camera", qos: .userInitiated)
    private var configured = false
    private var starting = false
    private var generation = 0
    private(set) var isEnrolling = false
    private var enrollmentDeadline: CFTimeInterval?
    private var lastAnalysis: CFTimeInterval = 0
    private var nextDistantBand = 0
    private var lastBodyAnalysis: CFTimeInterval = 0
    private var lastBodyCount = 0
    private var previewOpen = false
    private var nextBodyRow = 0
    private var tiledBodyRows: [Int: (time: CFTimeInterval, torsos: [Torso])] = [:]
    private var coverSources = CoverSources()
    private var faceModel: SFace?
    private var ownerEmbedding: FaceEmbedding?

    private(set) var isEnabled = false
    private(set) var hasOwner: Bool
    private(set) var hasLegacyOwner = false
    private(set) var modelLoadFailed = false
    private(set) var status: String
    var onAutomaticCover: ((CoverSources.Status) -> Void)?
    var onStatus: ((String) -> Void)?
    var onEnrollment: ((Bool) -> Void)?

    override init() {
        hasOwner = false
        status = CommandLine.arguments.contains("--self-test") ? "본인 미등록" : "본인 정보 확인 중"
        super.init()
    }

    func loadOwner() {
        guard !CommandLine.arguments.contains("--self-test") else { return }
        analysisQueue.async { [weak self] in
            guard let self else { return }
            self.faceModel = SFace()
            let failed = self.faceModel == nil
            let skipKeychain = CommandLine.arguments.contains("--no-keychain")
            let stored = skipKeychain ? nil : OwnerFaceStore.load()
            let legacy = !skipKeychain && OwnerFaceStore.hasLegacyRegistration
            self.ownerEmbedding = stored
            DispatchQueue.main.async {
                self.modelLoadFailed = failed
                self.hasOwner = stored != nil
                self.hasLegacyOwner = legacy
                self.updateStatus(failed ? "얼굴 모델을 열 수 없습니다" : stored == nil ? "SFace 본인 등록 필요" : "SFace 본인 등록됨 · 꺼짐")
            }
        }
    }

    func setGestureMonitoring(_ enabled: Bool) {
        guard gesturesRequested != enabled else { return }
        gesturesRequested = enabled
        if !enabled { manualBlack = false }
        analysisQueue.async { [weak self] in
            guard let self else { return }
            self.analyzeGestures = enabled
            self.fistHold = HandHold()
            self.palmHold = HandHold()
        }
    }

    private func startFailed(_ message: String) {
        isEnrolling = false
        updateStatus(message)
    }

    func start() {
        guard !CommandLine.arguments.contains("--self-test"), !isEnabled, !starting else { return }
        guard !modelLoadFailed else { updateStatus("얼굴 모델을 열 수 없습니다"); return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: beginCapture()
        case .notDetermined:
            starting = true
            let token = generation
            updateStatus("카메라 권한 확인 중")
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    self.starting = false
                    if granted { self.beginCapture() }
                    else { self.startFailed("카메라 권한이 필요합니다") }
                }
            }
        default: startFailed("카메라 권한이 꺼져 있습니다")
        }
    }

    func stop() {
        generation += 1
        starting = false
        isEnabled = false
        isEnrolling = false
        manualBlack = false
        updateStatus(hasOwner ? "본인 등록됨 · 꺼짐" : "본인 미등록")
        onAutomaticCover?(.init())
        analysisQueue.async { [weak self] in
            guard let self else { return }
            self.enrollmentDeadline = nil
            self.coverSources = CoverSources()
            self.fistHold = HandHold()
            self.palmHold = HandHold()
            self.ownerTrack = OwnerTrack()
            self.lastBodyAnalysis = 0
            self.lastBodyCount = 0
            self.lastBodies = []
            self.nextBodyRow = 0
            self.tiledBodyRows.removeAll()
            self.nextDistantBand = 0
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func enroll() {
        guard !modelLoadFailed else { updateStatus("얼굴 모델을 열 수 없습니다"); return }
        isEnrolling = true
        if !isEnabled { start(); return }
        updateStatus("혼자 카메라를 정면으로 보세요")
        analysisQueue.async { [weak self] in self?.enrollmentDeadline = CACurrentMediaTime() + 3 }
    }

    func resetOwner() -> Bool {
        if isEnabled || starting { stop() }
        let cleared = OwnerFaceStore.clear()
        if cleared {
            hasOwner = false
            hasLegacyOwner = false
            updateStatus("본인 미등록")
            onAutomaticCover?(.init())
            analysisQueue.async { [weak self] in self?.ownerEmbedding = nil }
        }
        return cleared
    }

    private func beginCapture() {
        guard !isEnabled, !starting else { return }
        starting = true
        generation += 1
        let token = generation
        updateStatus("카메라 준비 중")
        analysisQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.configureIfNeeded()
                self.session.startRunning()
                DispatchQueue.main.async {
                    guard token == self.generation else { return }
                    self.starting = false
                    guard self.session.isRunning else {
                        self.startFailed("카메라를 시작하지 못했습니다")
                        return
                    }
                    self.isEnabled = true
                    self.updateStatus(self.hasOwner ? "카메라 감지 중" : "본인 등록이 필요합니다")
                    if self.isEnrolling { self.enroll() }
                }
            } catch {
                DispatchQueue.main.async {
                    guard token == self.generation else { return }
                    self.starting = false
                    self.startFailed("카메라를 시작하지 못했습니다")
                }
            }
        }
    }

    private func configureIfNeeded() throws {
        guard !configured else { return }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(for: .video) else { throw NSError(domain: "WindowShade", code: 1) }

        let wideFormat = device.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return size.width > size.height && Double(size.width) / Double(size.height) < 1.5
        }.max { lhs, rhs in
            let a = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let b = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            return Int(a.width) * Int(a.height) < Int(b.width) * Int(b.height)
        }

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw NSError(domain: "WindowShade", code: 2) }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: analysisQueue)
        guard session.canAddOutput(output) else { throw NSError(domain: "WindowShade", code: 3) }
        session.addOutput(output)
        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if let wideFormat, (try? device.lockForConfiguration()) != nil {
            device.activeFormat = wideFormat
            device.unlockForConfiguration()
        }
        configured = true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - lastAnalysis >= 0.2,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastAnalysis = now
        let bodyRequest = VNDetectHumanBodyPoseRequest()
        let humanRequest = VNDetectHumanRectanglesRequest()
        humanRequest.upperBodyOnly = true
        let analyzeBodies = now - lastBodyAnalysis >= 0.5
        let gestureOn = (analyzeGestures || previewOpen) && ownerEmbedding != nil && enrollmentDeadline == nil &&
            !UserDefaults.standard.bool(forKey: "handGestureOff")
        let handRequest = VNDetectHumanHandPoseRequest()
        handRequest.maximumHandCount = 2
        var requests: [VNRequest] = analyzeBodies ? [bodyRequest, humanRequest] : []
        if gestureOn { requests.append(handRequest); if !analyzeBodies { requests.append(bodyRequest) } }
        if !requests.isEmpty {
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up)
            if (try? handler.perform(requests)) == nil {
                for request in requests where request.results == nil {
                    try? handler.perform([request])
                }
            }
        }
        if analyzeBodies {
            lastBodyAnalysis = now
            lastBodyCount = humanRequest.results?.count ?? 0
        }
        let reach = approachMeters()
        let distantBand = reach > distantSearchThreshold ? nextDistantBand : nil
        if distantBand != nil { nextDistantBand = (nextDistantBand + 1) % distantFaceBands.count }
        let faces = detectFaces(pixelBuffer, distantBand: distantBand)

        if let deadline = enrollmentDeadline {
            let embedding = faces.count == 1 && isFacing(faces[0]) && faces[0].boundingBox.width >= 0.12
                ? faceModel?.embedding(for: faces[0], in: pixelBuffer) : nil
            if let embedding {
                let saved = OwnerFaceStore.save(embedding)
                enrollmentDeadline = nil
                if saved {
                    ownerEmbedding = embedding
                    ownerTrack = OwnerTrack()
                    coverSources = CoverSources()
                }
                DispatchQueue.main.async {
                    guard self.isEnabled else { return }
                    if saved { self.hasOwner = true }
                    self.updateStatus(saved ? "본인 등록됨 · 카메라 감지 중" : "본인 정보를 저장하지 못했습니다")
                    self.isEnrolling = false
                    self.onEnrollment?(saved)
                }
                return
            }
            if now >= deadline {
                enrollmentDeadline = nil
                DispatchQueue.main.async {
                    guard self.isEnabled else { return }
                    self.updateStatus("혼자 정면을 보고 다시 시도하세요")
                    self.isEnrolling = false
                    self.onEnrollment?(false)
                }
            }
        }

        var ownerIndex: Int?
        var ownerMatch: OwnerMatch?
        var distances = [Float?](repeating: nil, count: faces.count)
        if let ownerEmbedding, let faceModel, !faces.isEmpty {
            var bestDistance = Float.greatestFiniteMagnitude
            let tolerance = ownerTolerance()
            for (index, face) in faces.enumerated() {
                guard let embedding = faceModel.embedding(for: face, in: pixelBuffer) else { continue }
                let distance = embedding.distance(to: ownerEmbedding)
                distances[index] = distance
                if let match = OwnerMatch.score(distance, tolerance: tolerance,
                                                overlapsOwner: ownerTrack.overlaps(face.boundingBox, now: now)),
                   distance < bestDistance {
                    bestDistance = distance
                    ownerIndex = index
                    ownerMatch = match
                }
            }
            if let ownerIndex, ownerMatch == .face {
                ownerTrack.mark(faces[ownerIndex].boundingBox, now: now)
            }
        }
        let holdAngle = coverHoldAngle()
        let sensitivity = StartSensitivity.current
        var debugFaces: [CameraDebug.Face] = faces.enumerated().map { index, face in
            let yawDegrees = face.yawForDecision.map { abs($0) * 180 / .pi }
            return .init(box: face.boundingBox, distance: distances[index], match: index == ownerIndex ? ownerMatch : nil,
                         direction: ScreenDirection(yawDegrees: yawDegrees, pitch: face.pitchForDecision,
                                                    visibleEyes: face.visibleEyes, holdAngle: holdAngle, sensitivity: sensitivity),
                         meters: faceMeters(face.boundingBox.width), distantBand: face.distantBand,
                         yawDegrees: face.preciseYaw.map { abs($0) * 180 / .pi },
                         pitchDegrees: face.precisePitch.map { abs($0) * 180 / .pi },
                         eyesForStartMissing: face.visibleEyes < sensitivity.start.eyes)
        }
        let poses = bodyRequest.results
        let canUseProfiles = sensitivity == .sensitive && ownerMatch == .face
        if canUseProfiles, let poses {
            let aspect = CGFloat(CVPixelBufferGetWidth(pixelBuffer)) / CGFloat(CVPixelBufferGetHeight(pixelBuffer))
            for pose in poses {
                guard let candidate = profileCandidate(pose, aspect: aspect), candidate.meters <= reach,
                      !debugFaces.contains(where: { sameFace($0.box, candidate.box) }) else { continue }
                debugFaces.append(candidate)
            }
        }
        coverSources.update(ownerEmbedding == nil ? [] : debugFaces, reach: reach, delay: coverReleaseDelay(),
                            scannedBand: distantBand, analyzedProfiles: !canUseProfiles || poses != nil, now: now)
        if analyzeBodies {
            let rectangles = (humanRequest.results ?? []).filter { $0.confidence >= 0.55 }.map(\.boundingBox)
            let knownFaces = debugFaces.map(\.box) + [ownerTrack.recentFace(at: now)].compactMap { $0 }
            let aspect = CGFloat(CVPixelBufferGetWidth(pixelBuffer)) / CGFloat(CVPixelBufferGetHeight(pixelBuffer))
            if previewOpen {
                let torsos = tiledPreviewTorsos(CIImage(cvPixelBuffer: pixelBuffer), row: nextBodyRow)
                tiledBodyRows[nextBodyRow] = (now, torsos)
                nextBodyRow = (nextBodyRow + 1) % bodyPreviewRows.count
            }
            let tiledTorsos = bodyPreviewRows.indices.flatMap { row -> [Torso] in
                guard previewOpen, let result = tiledBodyRows[row], now - result.time <= 2.4 else { return [] }
                return result.torsos
            }
            lastBodies = previewBodies(rectangles: rectangles, poses: poses ?? [], tiledTorsos: tiledTorsos,
                                       faces: knownFaces, aspect: aspect)
        }
        let directionAnchor = ownerIndex.map { faces[$0].boundingBox } ?? ownerTrack.recentFace(at: now)
        let automaticCover = coverSources.status(owner: directionAnchor, mirrored: connection.isVideoMirrored)
        var hands: [CameraDebug.Hand] = []
        var gestureSet: Bool?
        if gestureOn {
            // 가로:세로 비율. 세로 좌표를 가로 기준 길이로 맞춘다.
            let aspect = CGFloat(CVPixelBufferGetWidth(pixelBuffer)) / CGFloat(max(1, CVPixelBufferGetHeight(pixelBuffer)))
            func flat(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: p.y / aspect) }
            let ownerFace = ownerMatch == .face ? ownerIndex.map { faces[$0].boundingBox } : nil
            let poses = bodyRequest.results ?? []
            func joint(_ pose: VNHumanBodyPoseObservation, _ name: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
                guard let p = try? pose.recognizedPoint(name), p.confidence >= 0.2 else { return nil }
                return p.location
            }
            // 코나 목이 내 얼굴 상자 안에 있는 자세가 내 몸이다.
            let ownerPoseIndex = ownerFace.flatMap { face in
                poses.indices.first { i in
                    [joint(poses[i], .nose), joint(poses[i], .neck)].compactMap { $0 }
                        .contains { face.insetBy(dx: -face.width * 0.25, dy: -face.height * 0.6).contains($0) }
                }
            }
            func wrists(_ pose: VNHumanBodyPoseObservation) -> [CGPoint] {
                [joint(pose, .leftWrist), joint(pose, .rightWrist)].compactMap { $0.map(flat) }
            }
            let ownerWrists = ownerPoseIndex.map { wrists(poses[$0]) } ?? []
            let otherWrists = poses.indices.filter { $0 != ownerPoseIndex }.flatMap { wrists(poses[$0]) }
            func flatBox(_ b: CGRect) -> CGRect { CGRect(x: b.minX, y: b.minY / aspect, width: b.width, height: b.height / aspect) }
            let tips: [VNHumanHandPoseObservation.JointName] = [.indexTip, .middleTip, .ringTip, .littleTip]
            let bases: [VNHumanHandPoseObservation.JointName] = [.indexMCP, .middleMCP, .ringMCP, .littleMCP]
            for hand in handRequest.results ?? [] {
                guard let wrist = try? hand.recognizedPoint(.wrist), wrist.confidence >= 0.3 else { continue }
                func gap(_ name: VNHumanHandPoseObservation.JointName) -> CGFloat? {
                    guard let p = try? hand.recognizedPoint(name), p.confidence >= 0.3 else { return nil }
                    return hypot(p.location.x - wrist.location.x, (p.location.y - wrist.location.y) / aspect)
                }
                let fingers = zip(tips, bases).compactMap { tip, base in
                    gap(tip).flatMap { t in gap(base).map { (tip: t, base: $0) } }
                }
                guard let knuckle = try? hand.recognizedPoint(.middleMCP), knuckle.confidence >= 0.3 else { continue }
                let size = hypot(knuckle.location.x - wrist.location.x, (knuckle.location.y - wrist.location.y) / aspect)
                let mine = isOwnerHand(wrist: flat(wrist.location), size: size, owner: ownerFace.map(flatBox),
                                       ownerWrists: ownerWrists, otherWrists: otherWrists,
                                       otherFaces: faces.indices.filter { $0 != ownerIndex }.map { flatBox(faces[$0].boundingBox) })
                let state: Bool? = fingers.count < 3 ? nil : isFist(fingers) ? true : isOpenHand(fingers) ? false : nil
                hands.append(.init(point: wrist.location, fist: state, mine: mine))
            }
            if fistHold.update(fist: hands.contains { $0.mine && $0.fist == true }, now: now) { gestureSet = true }
            if palmHold.update(fist: hands.contains { $0.mine && $0.fist == false }, now: now) { gestureSet = false }
        }
        if analyzeGestures, let gestureSet {
            DispatchQueue.main.async {
                guard self.isEnabled, self.gesturesRequested, self.manualBlack != gestureSet else { return }
                self.manualBlack = gestureSet
                self.onGesture?()
            }
        }
        let gestureProgress = max(fistHold.progress, palmHold.progress)
        let faceCount = faces.count
        let bodyCount = lastBodyCount
        let debug = CameraDebug(faces: debugFaces, bodies: lastBodies, hands: hands, gestureProgress: gestureProgress,
                                sources: coverSources.active, reach: reach, time: now,
                                frameSize: CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer)))
        DispatchQueue.main.async {
            guard self.isEnabled else { return }
            self.onAutomaticCover?(automaticCover)
            self.onDebug?(debug)
            self.updateStatus(automaticCover.detectedCount > 0 ? "화면 방향 시선 \(automaticCover.detectedCount)명" :
                              self.hasOwner ? "카메라 감지 중 · 얼굴 \(faceCount)명 · 몸 \(bodyCount)명" : "본인 등록이 필요합니다")
        }
    }

    private func isFacing(_ face: SeenFace) -> Bool {
        facesScreen(yaw: face.yawForDecision, pitch: face.pitchForDecision, bothEyesVisible: face.visibleEyes == 2)
    }

    private func updateStatus(_ value: String) {
        guard status != value else { return }
        status = value
        onStatus?(value)
    }
}

// 기준선을 끌어 조절하는 눈금. 측정값이 마커로 함께 표시된다.
private final class ThresholdMeter: NSView {
    let lo: Double, hi: Double, limitLo: Double, limitHi: Double
    let leftText: String, rightText: String
    let minText: String, maxText: String
    let leftColor: NSColor, rightColor: NSColor
    var threshold: Double { didSet { needsDisplay = true } }
    var markers: [(value: Double, color: NSColor, label: String)] = [] { didSet { needsDisplay = true } }
    var onChange: ((Double) -> Void)?
    private let inset: CGFloat = 14

    init(frame: NSRect, range: ClosedRange<Double>, limits: ClosedRange<Double>, threshold: Double,
         left: (String, NSColor), right: (String, NSColor), ends: (String, String)) {
        lo = range.lowerBound; hi = range.upperBound
        limitLo = limits.lowerBound; limitHi = limits.upperBound
        self.threshold = threshold
        leftText = left.0; leftColor = left.1; rightText = right.0; rightColor = right.1
        minText = ends.0; maxText = ends.1
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }

    func x(_ value: Double) -> CGFloat {
        inset + CGFloat((min(hi, max(lo, value)) - lo) / (hi - lo)) * (bounds.width - 2 * inset)
    }
    func value(atX x: CGFloat) -> Double {
        let fraction = Double((x - inset) / (bounds.width - 2 * inset))
        return min(limitHi, max(limitLo, lo + fraction * (hi - lo)))
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { drag(event) }
    override func mouseDragged(with event: NSEvent) { drag(event) }
    private func drag(_ event: NSEvent) {
        threshold = value(atX: convert(event.locationInWindow, from: nil).x)
        onChange?(threshold)
    }

    private func text(_ string: String, at point: NSPoint, color: NSColor, size: CGFloat = 10.5) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: .medium),
                                                         .foregroundColor: color]
        (string as NSString).draw(at: point, withAttributes: attributes)
    }

    override func draw(_ dirtyRect: NSRect) {
        let bar = NSRect(x: inset, y: 30, width: bounds.width - 2 * inset, height: 20)
        let line = x(threshold)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: bar, xRadius: 6, yRadius: 6).addClip()
        leftColor.withAlphaComponent(0.5).setFill()
        NSRect(x: bar.minX, y: bar.minY, width: line - bar.minX, height: bar.height).fill()
        rightColor.withAlphaComponent(0.5).setFill()
        NSRect(x: line, y: bar.minY, width: bar.maxX - line, height: bar.height).fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.setFill()
        NSRect(x: line - 1.5, y: bar.minY - 6, width: 3, height: bar.height + 12).fill()
        NSBezierPath(ovalIn: NSRect(x: line - 8, y: bar.midY - 8, width: 16, height: 16)).fill()
        let dim = NSColor.secondaryLabelColor
        let leftLabel = "\(leftText)  \(minText)", rightLabel = "\(maxText)  \(rightText)"
        text(leftLabel, at: NSPoint(x: bar.minX, y: 8), color: .white, size: 12)
        let rightWidth = (rightLabel as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width
        text(rightLabel, at: NSPoint(x: bar.maxX - rightWidth, y: 8), color: .white, size: 12)
        _ = dim
        var labelEnds = [CGFloat(-10), CGFloat(-10)]
        let markerFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        for marker in markers.sorted(by: { $0.value < $1.value }) {
            let center = x(marker.value)
            marker.color.setFill()
            let triangle = NSBezierPath()
            triangle.move(to: NSPoint(x: center - 6, y: bar.maxY + 10))
            triangle.line(to: NSPoint(x: center + 6, y: bar.maxY + 10))
            triangle.line(to: NSPoint(x: center, y: bar.maxY + 1))
            triangle.fill()
            let width = (marker.label as NSString).size(withAttributes: [.font: markerFont]).width
            let left = max(0, min(bounds.width - width, center - width / 2))
            guard let row = labelEnds.firstIndex(where: { $0 + 4 <= left }) else { continue }
            labelEnds[row] = left + width
            text(marker.label, at: NSPoint(x: left, y: bar.maxY + 13 + CGFloat(row) * 13), color: marker.color)
        }
    }
}

private func previewRect(_ box: CGRect, frameSize: CGSize, in bounds: CGRect, mirrored: Bool) -> CGRect {
    guard frameSize.width > 0, frameSize.height > 0 else { return .zero }
    let scale = min(bounds.width / frameSize.width, bounds.height / frameSize.height)
    let width = frameSize.width * scale
    let height = frameSize.height * scale
    return CGRect(x: bounds.midX - width / 2 + (mirrored ? 1 - box.maxX : box.minX) * width,
                  y: bounds.midY - height / 2 + box.minY * height,
                  width: box.width * width, height: box.height * height)
}

private final class CameraOverlay: NSView {
    var previewLayer: AVCaptureVideoPreviewLayer?
    var frameStale = false { didSet { if frameStale != oldValue { needsDisplay = true } } }
    var debug: CameraDebug? { didSet { needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func label(_ string: String, at point: NSPoint, color: NSColor, occupied: inout [CGRect]) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                                                         .foregroundColor: NSColor.white]
        let size = (string as NSString).size(withAttributes: attributes)
        let width = size.width + 12, height = size.height + 4
        let x = max(bounds.minX, min(point.x, bounds.maxX - width))
        let rows = [point.y, point.y + height + 2, point.y - height - 2]
        guard let rect = rows.map({ y in
            CGRect(x: x, y: max(bounds.minY, min(y, bounds.maxY - height)), width: width, height: height)
        }).first(where: { candidate in !occupied.contains { $0.intersects(candidate) } }) else { return }
        occupied.append(rect)
        color.withAlphaComponent(0.92).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        (string as NSString).draw(at: NSPoint(x: rect.minX + 6, y: rect.minY + 2), withAttributes: attributes)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let layer = previewLayer, let debug else { return }
        var occupied: [CGRect] = []
        func project(_ box: CGRect) -> CGRect {
            previewRect(box, frameSize: debug.frameSize, in: bounds, mirrored: layer.connection?.isVideoMirrored == true)
        }
        for source in debug.sources {
            let face = project(source.box)
            let width = max(24, face.width + 6), height = max(24, face.height + 6)
            let rect = CGRect(x: face.midX - width / 2, y: face.midY - height / 2, width: width, height: height)
            let recent = !frameStale && !source.isHolding
            let outline = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
            if !recent { outline.setLineDash([6, 4], count: 2, phase: 0) }
            outline.lineWidth = 3
            NSColor.systemRed.setStroke()
            outline.stroke()
            let distance = String(format: "약 %.1fm", source.meters)
            let angle = source.yawDegrees.map { String(format: " · 좌우 %.0f°", $0) } ?? ""
            let reason = !recent ? "👤 마지막 감지 위치" :
                source.profile ? "👤 옆얼굴 보조 · 시선 감지" :
                source.direction == .withinHoldAngle ? "👤 각도 안쪽 · 감지 유지" : "👤 시선 감지"
            label(reason + " · " + distance + (recent ? angle : ""),
                  at: NSPoint(x: rect.minX, y: rect.maxY + 4), color: .systemRed, occupied: &occupied)
        }
        for face in debug.faces where !frameStale {
            if debug.sources.contains(where: { sameFace($0.box, face.box) }) { continue }
            let rect = project(face.box)
            let far = face.meters > debug.reach
            let color: NSColor = face.owner ? .systemGreen : (far || face.direction == .unknown ? .systemGray : .systemOrange)
            color.setStroke()
            let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
            path.lineWidth = 3
            path.stroke()
            let meters = String(format: "약 %.1fm", face.meters)
            let directionText: String
            switch face.direction {
            case .toward: directionText = "화면 방향"
            case .withinHoldAngle: directionText = face.eyesForStartMissing ? "눈 감지 부족" : "시작 각도 밖"
            case .away: directionText = "방향 밖"
            case .unknown: directionText = face.eyesForStartMissing ? "눈 감지 부족" : "방향 확인 안 됨"
            }
            let angle = face.yawDegrees.map { String(format: " · %.0f°", $0) } ?? ""
            let name = face.match.map { "나 · \(face.ownerAngles) · \($0.rawValue)" } ??
                "다른 사람 · \(meters) · " + (far ? "거리 밖" : directionText + angle)
            let score = face.distance.map { String(format: " · 점수 %.2f", $0) } ?? ""
            label(name + score, at: NSPoint(x: rect.minX, y: rect.maxY + 4), color: color, occupied: &occupied)
        }
        func point(_ p: CGPoint) -> CGPoint {
            project(CGRect(origin: p, size: .zero)).origin
        }
        for hand in debug.hands where !frameStale {
            let center = point(hand.point)
            let color: NSColor = hand.mine ? .systemBlue : .systemGray
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - 11, y: center.y - 11, width: 22, height: 22)).fill()
            let state = hand.fist == true ? "✊ 주먹" : hand.fist == false ? "✋ 손바닥" : "손"
            let text = !hand.mine ? "다른 손 · 무시" :
                state + (hand.fist != nil && debug.gestureProgress < 1 ? String(format: " · %.1f초", debug.gestureProgress) : "")
            label(text, at: NSPoint(x: center.x - 30, y: center.y + 16), color: color, occupied: &occupied)
        }
        for body in debug.bodies where !frameStale {
            let rect = project(body.box)
            let color = NSColor.systemGray
            color.setStroke()
            let outline = NSBezierPath(rect: rect)
            outline.lineWidth = 2
            outline.setLineDash([5, 4], count: 2, phase: 0)
            outline.stroke()
            let distance = body.meters.map { String(format: " · 약 %.1fm", $0) } ?? " · 거리 추정 불가"
            label("상반신" + distance + " · 얼굴 미감지",
                  at: NSPoint(x: rect.minX, y: rect.minY - 20), color: color, occupied: &occupied)
        }
    }
}

// 카메라가 실제로 보는 것과 판별 기준을 한 화면에서 보며 조절하는 창.
private final class CameraPreviewPanel: NSPanel, NSWindowDelegate {
    private let camera: CameraGuard
    private let previewLayer: AVCaptureVideoPreviewLayer
    private let overlay = CameraOverlay()
    private let status = NSTextField(labelWithString: "")
    private let diagnostics = NSTextField(labelWithString: "최근 10초 · 분석 대기 중")
    private var samples: [(time: CFTimeInterval, face: Bool, owner: Bool)] = []
    private let faceMeter: ThresholdMeter
    private let bodyMeter: ThresholdMeter
    private var timer: Timer?
    private let faceTitle = NSTextField(labelWithString: "")
    private let bodyTitle = NSTextField(labelWithString: "")
    var onClose: (() -> Void)?

    var activeMaskCount: () -> Int = { 0 }

    init(camera: CameraGuard) {
        self.camera = camera
        previewLayer = AVCaptureVideoPreviewLayer(session: camera.captureSession)
        faceMeter = ThresholdMeter(frame: NSRect(x: 20, y: 0, width: 480, height: 96), range: ownerToleranceRange,
                                   limits: ownerToleranceRange, threshold: Double(ownerTolerance()),
                                   left: ("엄격히", .systemGreen), right: ("완만히", .systemRed), ends: ("0.25", "0.65"))
        bodyMeter = ThresholdMeter(frame: NSRect(x: 20, y: 0, width: 480, height: 96), range: approachRange,
                                   limits: approachRange, threshold: Double(approachMeters()),
                                   left: ("가까이", .systemRed), right: ("멀리", .systemGray), ends: ("0.5m", "30m"))
        super.init(contentRect: NSRect(x: 0, y: 0, width: 520, height: 700),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "카메라 트래킹 미리보기"
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        delegate = self

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 700))
        func caption(_ head: NSTextField, _ detail: String, y: CGFloat) {
            head.font = .systemFont(ofSize: 13, weight: .bold)
            head.frame = NSRect(x: 20, y: y + 17, width: 480, height: 18)
            let body = NSTextField(labelWithString: detail)
            body.font = .systemFont(ofSize: 11.5)
            body.textColor = .secondaryLabelColor
            body.frame = NSRect(x: 20, y: y, width: 480, height: 16)
            content.addSubview(head)
            content.addSubview(body)
        }
        var y: CGFloat = 12
        bodyMeter.frame.origin.y = y; content.addSubview(bodyMeter); y += 96
        caption(bodyTitle, "얼굴·어깨 크기로 거리를 추정합니다. 먼 곳은 화질과 조명에 따라 달라집니다.", y: y); y += 40
        faceMeter.frame.origin.y = y; content.addSubview(faceMeter); y += 96
        caption(faceTitle, "점수가 낮을수록 등록한 얼굴에 가깝습니다", y: y); y += 42
        let legend = NSTextField(wrappingLabelWithString: "빨간 테두리 시선 감지 · 빨간 점선 마지막 감지 위치\n초록 나 · 주황 다른 사람 · 회색 거리 밖·방향 불명·상반신\n파란 원 내 손 · 카메라 반응을 켠 가리개만 손 신호에 반응")
        legend.font = .systemFont(ofSize: 11)
        legend.textColor = .secondaryLabelColor
        legend.frame = NSRect(x: 20, y: y, width: 480, height: 48)
        content.addSubview(legend)
        y += 54
        refreshTitles()
        let preview = NSView(frame: NSRect(x: 20, y: y, width: 480, height: 290))
        preview.wantsLayer = true
        preview.layer?.backgroundColor = NSColor.black.cgColor
        preview.layer?.cornerRadius = 10
        preview.layer?.masksToBounds = true
        previewLayer.videoGravity = .resizeAspect
        previewLayer.frame = preview.bounds
        preview.layer?.addSublayer(previewLayer)
        content.addSubview(preview)
        overlay.frame = preview.frame
        overlay.previewLayer = previewLayer
        content.addSubview(overlay)
        y += 298
        diagnostics.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        diagnostics.textColor = .secondaryLabelColor
        diagnostics.frame = NSRect(x: 20, y: y, width: 480, height: 18)
        content.addSubview(diagnostics)
        y += 20
        status.font = .systemFont(ofSize: 14, weight: .bold)
        status.frame = NSRect(x: 20, y: y, width: 480, height: 22)
        content.addSubview(status)
        y += 34
        content.frame.size.height = y
        contentView = content
        setContentSize(NSSize(width: 520, height: y))

        // 값은 바로 저장되고 카메라가 0.2초마다 새 값으로 판단한다.
        faceMeter.onChange = { [weak self] in
            UserDefaults.standard.set($0, forKey: ownerToleranceKey)
            self?.samples.removeAll()
            self?.refreshTitles()
        }
        bodyMeter.onChange = { [weak self] in
            UserDefaults.standard.set((($0 * 10).rounded()) / 10, forKey: "approachMeters")
            self?.bodyMeter.threshold = Double(approachMeters())
            self?.refreshTitles()
            self?.overlay.needsDisplay = true
        }
    }

    func present() {
        camera.onDebug = { [weak self] in self?.update($0) }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.mirrorPreview()
            guard let self else { return }
            if self.camera.isEnabled, let debug = self.overlay.debug {
                guard CACurrentMediaTime() - debug.time > 2 else { return }
                if !debug.sources.isEmpty {
                    self.overlay.frameStale = true
                    self.show("마지막 감지 위치 · 영상 대기 중", .systemRed)
                    return
                }
            }
            self.overlay.debug = nil
            self.faceMeter.markers = []
            self.bodyMeter.markers = []
            self.samples.removeAll()
            self.diagnostics.stringValue = "최근 10초 · 분석 대기 중"
            self.show(self.camera.isEnabled ? "카메라 프레임을 기다리는 중" : self.camera.status, .secondaryLabelColor)
        }
        center()
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    private func refreshTitles() {
        faceTitle.stringValue = String(format: "① 본인 인식 기준 (SFace) · 현재 %.2f", faceMeter.threshold)
        bodyTitle.stringValue = String(format: "② 반응 거리 · 약 %.1fm 안쪽", bodyMeter.threshold)
    }

    // 거울처럼 좌우를 뒤집어 보여준다. 연결은 카메라가 시작된 뒤에 생기므로 매번 확인한다.
    private func mirrorPreview() {
        guard let connection = previewLayer.connection, connection.isVideoMirroringSupported,
              !connection.isVideoMirrored || connection.automaticallyAdjustsVideoMirroring else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = true
    }

    private func show(_ text: String, _ color: NSColor) {
        status.stringValue = "● " + text
        status.textColor = color
    }

    private func update(_ debug: CameraDebug) {
        mirrorPreview()
        overlay.frameStale = false
        overlay.debug = debug
        let reach = debug.reach
        let tolerance = Double(ownerTolerance())
        if abs(faceMeter.threshold - tolerance) > 0.0001 {
            samples.removeAll()
            faceMeter.threshold = tolerance
        }
        bodyMeter.threshold = Double(reach)
        refreshTitles()
        samples.removeAll { debug.time - $0.time > 10 }
        samples.append((debug.time, !debug.faces.isEmpty, debug.faces.contains(where: \.owner)))
        let faceCount = samples.filter(\.face).count
        let ownerCount = samples.filter(\.owner).count
        let ownerSummary = camera.hasOwner ? "본인 \(ownerCount)/\(samples.count)" : "본인 미등록"
        diagnostics.stringValue = "최근 10초 · 얼굴 \(faceCount)/\(samples.count) · \(ownerSummary) 프레임"
        faceMeter.markers = debug.faces.compactMap { face in
            face.distance.map { distance in
                let name = face.owner ? "나" : "남"
                return (Double(distance), face.owner ? NSColor.systemGreen : NSColor.systemRed,
                        name + String(format: " %.2f", distance))
            }
        }
        bodyMeter.markers = debug.faces.map { face in
            let causesCover = debug.sources.contains { sameFace($0.box, face.box) }
            return (Double(face.meters), face.owner ? .systemGreen : causesCover ? .systemRed : .systemGray,
                    (face.owner ? "나" : "남") + String(format: " %.1fm", face.meters))
        } + debug.bodies.compactMap { body in
            body.meters.map { (Double($0), .systemGray, String(format: "몸 %.1fm", $0)) }
        }
        if !camera.hasOwner { show("SFace 본인 등록 필요 · ◐ → 카메라 트래킹 → 나로 지정…", .systemOrange) }
        else if !debug.sources.isEmpty || camera.manualBlack {
            let count = debug.sources.count { !$0.isHolding }
            var reasons: [String] = []
            if camera.manualBlack { reasons.append("✊ 손 신호") }
            if count > 0 { reasons.append("👤 시선 감지 \(count)명") }
            else if !debug.sources.isEmpty { reasons.append("마지막 감지 위치") }
            let masks = activeMaskCount()
            reasons.append(masks > 0 ? "가리개 \(masks)개 작동 중" : "가림 없음")
            show(reasons.joined(separator: " · "), debug.sources.isEmpty ? .systemBlue : .systemRed)
        } else if !debug.bodies.isEmpty { show("상반신 \(debug.bodies.count)곳 · 얼굴 미감지", .secondaryLabelColor) }
        else if debug.faces.isEmpty { show("얼굴이 보이지 않습니다", .secondaryLabelColor) }
        else if debug.faces.contains(where: { !$0.owner }) { show("화면 쪽을 향한 다른 얼굴이 없습니다", .systemGreen) }
        else { show("나만 보입니다", .systemGreen) }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        camera.onDebug = nil
        onClose?()
    }
}

private enum GazeAlertEffect: Int, CaseIterable {
    // Keep the existing values for shake and highlight. The removed effect used 1.
    case off = 0, shake = 2, highlight = 3

    static let preference = "gazeAlertEffect"
    static var current: Self { selected(in: .standard) }

    static func selected(in defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.integer(forKey: preference)) ?? .off
    }

    var title: String {
        switch self {
        case .off: "효과 없음"
        case .shake: "살짝 흔들기"
        case .highlight: "테두리 밝히기"
        }
    }

    var detail: String {
        switch self {
        case .off: "인원 증가 효과 끄기"
        case .shake: "이모지와 숫자가 좌우로 짧게 움직임"
        case .highlight: "테두리 색이 잠깐 밝아짐"
        }
    }

    func respectingReducedMotion(_ reduceMotion: Bool) -> Self {
        reduceMotion && self != .off ? .highlight : self
    }
}

private enum GazeDistanceDisplay: Int, CaseIterable {
    case hidden, nearest, directional

    static let preference = "gazeDistanceDisplay"

    static func selected(in defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.integer(forKey: preference)) ?? .hidden
    }

    var title: String {
        switch self {
        case .hidden: "숨기기"
        case .nearest: "가장 가까운 거리"
        case .directional: "방향별 거리"
        }
    }

    var size: NSSize {
        switch self {
        case .hidden: NSSize(width: 68, height: 36)
        case .nearest: NSSize(width: 68, height: 60)
        case .directional: NSSize(width: 180, height: 60)
        }
    }

    var badgeOrigin: NSPoint {
        NSPoint(x: (size.width - 68) / 2, y: self == .hidden ? 0 : 24)
    }

    static func text(_ distance: CGFloat?) -> String? {
        guard let distance, distance.isFinite, distance >= 0 else { return nil }
        return String(format: "%.1fm", distance)
    }
}

private enum GazeIcon: Int, CaseIterable {
    case person, eyes, bell, warning, hidden, custom

    static let preference = "gazeIcon"
    static let customPreference = "gazeCustomIcon"

    static func selected(in defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.integer(forKey: preference)) ?? .person
    }

    static func composedCharacter(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1))
    }

    func symbol(in defaults: UserDefaults) -> String {
        switch self {
        case .person: "👤"
        case .eyes: "👀"
        case .bell: "🔔"
        case .warning: "⚠️"
        case .hidden: ""
        case .custom: Self.composedCharacter(defaults.string(forKey: Self.customPreference) ?? "")
        }
    }

    var title: String {
        switch self {
        case .person: "👤 사람"
        case .eyes: "👀 눈"
        case .bell: "🔔 종"
        case .warning: "⚠️ 경고"
        case .hidden: "아이콘 없음"
        case .custom: "직접 입력"
        }
    }
}

private final class GazeBadgeView: NSView {
    private final class DragLabel: NSTextField {
        override var mouseDownCanMoveWindow: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            guard !stringValue.isEmpty, let font, let context = NSGraphicsContext.current?.cgContext else { return }
            let attributed = NSAttributedString(string: stringValue, attributes: [
                .font: font, .foregroundColor: textColor ?? NSColor.white
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            let ink = CTLineGetImageBounds(line, nil)
            guard !ink.isEmpty else { super.draw(dirtyRect); return }

            // Center the actual glyphs. Equal-height NSTextField frames can have different baselines.
            context.saveGState()
            if isFlipped {
                context.translateBy(x: 0, y: bounds.minY + bounds.maxY)
                context.scaleBy(x: 1, y: -1)
            }
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: bounds.midX - ink.midX, y: bounds.midY - ink.midY)
            CTLineDraw(line, context)
            context.restoreGState()
        }
    }

    private let capsule = NSView(frame: NSRect(origin: .zero, size: GazeDistanceDisplay.hidden.size))
    private let label = DragLabel(labelWithString: "")
    private let nearest = DragLabel(labelWithString: "")
    private static let distanceHeight: CGFloat = 16
    private static let distanceGap: CGFloat = 6
    private var directionLabels: [GazeSector: NSTextField] = [:]
    private var directionLayers: [GazeSector: CAShapeLayer] = [:]
    private var blinkBands: [GazeSector: Int] = [:]

    init() {
        let size = GazeDistanceDisplay.hidden.size
        super.init(frame: NSRect(origin: .zero, size: size))
        wantsLayer = true
        capsule.wantsLayer = true
        capsule.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1).cgColor
        capsule.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.19).cgColor
        capsule.layer?.borderWidth = 1
        capsule.layer?.cornerRadius = size.height / 2
        addSubview(capsule)
        label.alignment = .center
        label.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        label.wantsLayer = true
        label.textColor = .white
        label.setAccessibilityLabel("화면을 보는 사람 수")
        label.frame = capsule.bounds.insetBy(dx: 4, dy: 0)
        capsule.addSubview(label)
        nearest.setAccessibilityLabel("가장 가까운 거리")
        addDistanceLabel(nearest)

        for direction in GazeSector.allCases {
            let distance = DragLabel(labelWithString: "")
            distance.setAccessibilityLabel(direction.title + "에서 가장 가까운 거리")
            directionLabels[direction] = distance
            addDistanceLabel(distance)
            let segment = CAShapeLayer()
            segment.fillColor = nil
            segment.strokeColor = NSColor(calibratedRed: 1, green: 0.68, blue: 0.30, alpha: 1).cgColor
            segment.lineWidth = 3
            segment.lineCap = .round
            segment.opacity = 0
            directionLayers[direction] = segment
            capsule.layer?.addSublayer(segment)
        }
        layoutDirectionMarks(circular: false)
    }

    required init?(coder: NSCoder) { nil }

    private func layoutDirectionMarks(circular: Bool) {
        let radius: CGFloat = 15.5
        let leftCenter = CGPoint(x: 18, y: 18)
        let rightCenter = CGPoint(x: capsule.bounds.width - 18, y: 18)
        let bottom = leftCenter.y - radius
        let bottomRight = 0.445
        // Leave roughly four points between the rounded ends of neighboring strokes.
        let sideLower = bottomRight - 0.15

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for direction in GazeSector.allCases {
            let path = CGMutablePath()
            if circular {
                // From 9 to 3 o'clock via 6.
                let angle = CGFloat.pi + CGFloat(direction.rawValue) * .pi / 4
                let halfArc = CGFloat.pi / 8 - 3 / radius
                path.addArc(center: leftCenter, radius: radius, startAngle: angle - halfArc,
                            endAngle: angle + halfArc, clockwise: false)
            } else {
                switch direction {
                case .left:
                    path.addArc(center: leftCenter, radius: radius, startAngle: .pi * 0.61,
                                endAngle: .pi * (1 + sideLower), clockwise: false)
                case .behind:
                    path.addArc(center: leftCenter, radius: radius,
                                startAngle: .pi * (1 + bottomRight), endAngle: .pi * 1.5, clockwise: false)
                    path.addLine(to: CGPoint(x: rightCenter.x, y: bottom))
                    path.addArc(center: rightCenter, radius: radius,
                                startAngle: -.pi * 0.5, endAngle: -.pi * bottomRight, clockwise: false)
                case .right:
                    path.addArc(center: rightCenter, radius: radius,
                                startAngle: -.pi * sideLower, endAngle: .pi * 0.39, clockwise: false)
                case .leftRear, .rightRear: break
                }
            }
            directionLayers[direction]?.frame = capsule.bounds
            directionLayers[direction]?.path = path
        }
        CATransaction.commit()
    }

    private func addDistanceLabel(_ distance: NSTextField) {
        distance.alignment = .center
        distance.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        distance.textColor = .white
        distance.wantsLayer = true
        distance.layer?.backgroundColor = NSColor(calibratedWhite: 0.15, alpha: 0.95).cgColor
        distance.layer?.cornerRadius = Self.distanceHeight / 2
        distance.isHidden = true
        addSubview(distance)
    }

    private func setDistance(_ label: NSTextField, meters: CGFloat?, direction: GazeSector? = nil) {
        guard let text = GazeDistanceDisplay.text(meters), let font = label.font else {
            label.isHidden = true
            return
        }
        if label.stringValue != text { label.stringValue = text }
        let bounds = capsule.frame
        let height = Self.distanceHeight
        let gap = Self.distanceGap
        let width = min(50, max(34, ceil((text as NSString).size(withAttributes: [.font: font]).width) + 10))
        let x: CGFloat
        let y: CGFloat
        switch direction {
        case .left?:
            x = bounds.minX - gap - width
            y = bounds.midY - height / 2
        case .right?:
            x = bounds.maxX + gap
            y = bounds.midY - height / 2
        case .leftRear?, .rightRear?:
            // Reserve the middle 50pt of this row for the longest center distance.
            let gapFromCenter: CGFloat = 28
            x = direction == .leftRear ? bounds.midX - gapFromCenter - width : bounds.midX + gapFromCenter
            y = bounds.minY - height
        case .behind?, nil:
            x = bounds.midX - width / 2
            y = bounds.minY - gap - height
        }
        label.frame = NSRect(x: x, y: y, width: width, height: height)
        label.isHidden = false
    }

    func update(count: Int?, status: String, icon: String = "👤", distanceDisplay: GazeDistanceDisplay = .hidden,
                nearestDistance: CGFloat? = nil, sectorDistances: [GazeSector: CGFloat] = [:],
                showBorders: Bool = true, steadyBorder: Bool = false, variesStrength: Bool = false,
                cadence: GazeBlinkCadence = .init(defaults: .standard), preview: Bool = false) {
        let circular = icon.isEmpty
        let directionDistances: [GazeSector: CGFloat]
        if circular {
            directionDistances = sectorDistances
        } else {
            let edges = GazeSector.grouped(sectorDistances)
            directionDistances = Dictionary(uniqueKeysWithValues: GazeSector.coarse.compactMap { sector in
                edges[sector.edge].map { (sector, $0) }
            })
        }
        let diameter = capsule.bounds.height
        let width = circular ? diameter : GazeDistanceDisplay.hidden.size.width
        let origin = distanceDisplay.badgeOrigin
        let shapeChanged = capsule.bounds.width != width
        capsule.frame = NSRect(x: origin.x + (GazeDistanceDisplay.hidden.size.width - width) / 2,
                               y: origin.y, width: width, height: diameter)
        if shapeChanged {
            label.frame = capsule.bounds.insetBy(dx: circular ? 2 : 4, dy: 0)
            layoutDirectionMarks(circular: circular)
        }
        setDistance(nearest, meters: distanceDisplay == .nearest ? nearestDistance : nil)
        for (direction, distanceLabel) in directionLabels {
            setDistance(distanceLabel, meters: distanceDisplay == .directional ? directionDistances[direction] : nil,
                        direction: direction)
        }

        let prefix = icon.isEmpty ? "" : icon + " "
        let text = prefix + (count.map(String.init) ?? "–")
        let fontSize: CGFloat = circular && text.count > 2 ? 12 : 16
        if label.font?.pointSize != fontSize {
            label.font = .monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
        }
        if label.stringValue != text { label.stringValue = text }
        let names = GazeSector.allCases.filter {
            (showBorders || distanceDisplay == .directional) && directionDistances[$0] != nil
        }.map(\.title).joined(separator: ", ")
        let summary = (count.map { "\($0)명" } ?? status) + (names.isEmpty ? "" : " · " + names)
        let tip = "시선 알리미 · " + summary
        if label.toolTip != tip {
            label.setAccessibilityValue(summary)
            label.toolTip = tip
        }

        let reduceMotion = steadyBorder || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for (direction, segment) in directionLayers {
            blinkBands[direction] = cadence.apply(
                to: segment, distance: showBorders ? directionDistances[direction] : nil,
                previous: blinkBands[direction], reduceMotion: reduceMotion,
                variesStrength: variesStrength, preview: preview)
        }
    }

    func play(_ requested: GazeAlertEffect) {
        let effect = requested.respectingReducedMotion(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        guard let capsule = capsule.layer, let text = label.layer else { return }
        text.removeAnimation(forKey: "gazeMovement")
        capsule.removeAnimation(forKey: "gazeHighlight")
        capsule.removeAnimation(forKey: "gazeBorderWidth")

        func animate(_ layer: CALayer, key: String, property: String, values: [Any],
                     times: [NSNumber], duration: CFTimeInterval) {
            let animation = CAKeyframeAnimation(keyPath: property)
            animation.values = values
            animation.keyTimes = times
            animation.duration = duration
            animation.calculationMode = .linear
            layer.add(animation, forKey: key)
        }

        switch effect {
        case .off:
            break
        case .shake:
            animate(text, key: "gazeMovement", property: "transform.translation.x",
                    values: [0, -6, 6, -4, 4, 0], times: [0, 0.16, 0.34, 0.53, 0.68, 1], duration: 0.62)
        case .highlight:
            let normal = capsule.borderColor ?? NSColor.clear.cgColor
            let bright = NSColor(calibratedRed: 0.30, green: 0.78, blue: 1, alpha: 1).cgColor
            animate(capsule, key: "gazeHighlight", property: "borderColor",
                    values: [normal, bright, bright, normal], times: [0, 0.20, 0.56, 1], duration: 1.15)
            animate(capsule, key: "gazeBorderWidth", property: "borderWidth",
                    values: [1, 2.5, 2.5, 1], times: [0, 0.20, 0.56, 1], duration: 1.15)
        }
    }

}

private final class GazeCounterPanel: NSPanel, NSWindowDelegate {
    private static let positionKey = "gazeCounterPosition"
    private let badge = GazeBadgeView()
    private let defaults: UserDefaults
    private var previousCount: Int?
    private var lastEffectTime = -Double.infinity
    private var distanceDisplay: GazeDistanceDisplay

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let display = GazeDistanceDisplay.selected(in: defaults)
        distanceDisplay = display
        let size = display.size
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "시선 알리미"
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        contentView = badge

        let saved = defaults.string(forKey: Self.positionKey).map(NSPointFromString)
        if let saved, let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(saved) }) {
            setFrameOrigin(visibleOrigin(for: saved, on: screen))
        } else if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - size.width - 20,
                                   y: screen.visibleFrame.maxY - size.height - 18))
        }
        delegate = self
    }

    private var badgePosition: NSPoint {
        let offset = distanceDisplay.badgeOrigin
        return NSPoint(x: frame.minX + offset.x, y: frame.minY + offset.y)
    }

    private func visibleOrigin(for badgePosition: NSPoint, on screen: NSScreen?) -> NSPoint {
        let offset = distanceDisplay.badgeOrigin
        let origin = NSPoint(x: badgePosition.x - offset.x, y: badgePosition.y - offset.y)
        guard let bounds = screen?.visibleFrame else { return origin }
        let size = distanceDisplay.size
        return NSPoint(x: max(bounds.minX, min(origin.x, bounds.maxX - size.width)),
                       y: max(bounds.minY, min(origin.y, bounds.maxY - size.height)))
    }

    func update(count: Int?, status: String, effect: GazeAlertEffect = .off, nearestDistance: CGFloat? = nil,
                sectorDistances: [GazeSector: CGFloat] = [:]) {
        let display = GazeDistanceDisplay.selected(in: defaults)
        let icon = GazeIcon.selected(in: defaults).symbol(in: defaults)
        if display != distanceDisplay {
            let position = badgePosition
            let targetScreen = screen
            distanceDisplay = display
            setFrame(NSRect(origin: visibleOrigin(for: position, on: targetScreen), size: display.size), display: true)
        }
        let increased = count.map { $0 > (previousCount ?? 0) } ?? false
        previousCount = count
        badge.update(count: count, status: status, icon: icon,
                     distanceDisplay: display, nearestDistance: nearestDistance,
                     sectorDistances: sectorDistances, showBorders: GazeDirection.enabled(in: defaults),
                     steadyBorder: GazeBlinkCadence.steady(in: defaults),
                     variesStrength: defaults.bool(forKey: GazeBlinkCadence.badgeStrengthKey), cadence: .init(defaults: defaults))
        guard increased, isVisible, effect != .off else { return }
        let now = CACurrentMediaTime()
        guard now - lastEffectTime >= 1.5 else { return }
        lastEffectTime = now
        badge.play(effect)
    }

    func windowDidMove(_ notification: Notification) {
        defaults.set(NSStringFromPoint(badgePosition), forKey: Self.positionKey)
    }
}

private enum GazeAlertPresentation: Int, CaseIterable {
    case badge, monitor, both

    static let preference = "gazeAlertPresentation"

    static func selected(in defaults: UserDefaults = .standard) -> Self {
        if let saved = defaults.object(forKey: preference) as? Int, let mode = Self(rawValue: saved) { return mode }
        // Existing installations had a switch that added monitor borders to the badge.
        return defaults.bool(forKey: "gazeMonitorBorderEnabled") ? .both : .badge
    }

    var title: String {
        switch self {
        case .badge: "알리미만"
        case .monitor: "모니터만"
        case .both: "둘 다"
        }
    }

    var showsBadge: Bool { self != .monitor }
    var showsMonitor: Bool { self != .badge }
}

private struct GazeMonitorStyle: Equatable {
    static let thicknessKey = "gazeMonitorBorderThickness"
    static let insetKey = "gazeMonitorBorderInset"
    static let glowKey = "gazeMonitorBorderGlow"
    static let thicknessRange = 2...20
    static let insetRange = 0...40

    let thickness: CGFloat
    let inset: CGFloat
    let glow: Bool
    let variesStrength: Bool
    let cadence: GazeBlinkCadence
    let color: NSColor

    init(defaults: UserDefaults, scale: CGFloat = 1) {
        func read(_ key: String, in range: ClosedRange<Int>, fallback: Int) -> CGFloat {
            let value = defaults.object(forKey: key) as? Int ?? fallback
            return CGFloat(max(range.lowerBound, min(value, range.upperBound)))
        }
        thickness = read(Self.thicknessKey, in: Self.thicknessRange, fallback: 5) * scale
        inset = read(Self.insetKey, in: Self.insetRange, fallback: 1) * scale
        glow = defaults.object(forKey: Self.glowKey) as? Bool ?? true
        variesStrength = GazeBlinkCadence.variesStrength(in: defaults)
        cadence = GazeBlinkCadence(defaults: defaults)
        color = GazeMonitorPreferences.color(in: defaults)
    }

    var glowDepth: CGFloat { glow ? max(15, ceil(thickness * 1.8)) : 0 }
}

private enum GazeMonitorPreferences {
    static let targetKey = "gazeMonitorBorderTarget"
    static let colorKey = "gazeMonitorBorderColor"
    static let primary = "primary"
    static let all = "all"
    static let defaultColor = NSColor(srgbRed: 1, green: 0.68, blue: 0.30, alpha: 1)

    static func id(for screen: NSScreen) -> String {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return screen.localizedName
        }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else {
            return number.stringValue
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    static func target(in defaults: UserDefaults) -> String { defaults.string(forKey: targetKey) ?? primary }

    static func selectedScreens(in defaults: UserDefaults, screens: [NSScreen]) -> [NSScreen] {
        switch target(in: defaults) {
        case primary: return Array(screens.prefix(1))
        case all: return screens
        case let id: return screens.filter { Self.id(for: $0) == id }
        }
    }

    static func color(in defaults: UserDefaults) -> NSColor {
        guard let values = defaults.array(forKey: colorKey) as? [Double], values.count == 3,
              values.allSatisfy({ (0...1).contains($0) }) else { return defaultColor }
        return NSColor(srgbRed: values[0], green: values[1], blue: values[2], alpha: 1)
    }
}

// The miniature and display edges share geometry, color, glow and blink rendering.
private final class GazeStripe: NSView {
    private var blinkBand: Int?
    private var lastStyle: GazeMonitorStyle?
    private var edge: GazeDirection?
    private var lastSize: CGSize = .zero

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { nil }

    static func edgeFrame(in screen: CGRect, direction: GazeDirection, style: GazeMonitorStyle) -> CGRect {
        let area = screen.insetBy(dx: style.inset, dy: style.inset)
        let depth = ceil(style.thickness + style.glowDepth)
        switch direction {
        case .left, .right:
            return CGRect(x: direction == .left ? area.minX : area.maxX - depth, y: area.minY,
                          width: depth, height: area.height)
        case .behind:
            return CGRect(x: area.minX, y: area.minY, width: area.width, height: depth)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let style = lastStyle, let edge, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: bounds)
        let w = bounds.width, h = bounds.height
        func fill(_ depth: CGFloat, color: NSColor) {
            ctx.setFillColor(color.cgColor)
            switch edge {
            case .left: ctx.fill(CGRect(x: 0, y: 0, width: depth, height: h))
            case .right: ctx.fill(CGRect(x: w - depth, y: 0, width: depth, height: h))
            case .behind: ctx.fill(CGRect(x: 0, y: 0, width: w, height: depth))
            }
        }
        if style.glow {
            // Nested translucent bands approximate the falloff without a square gradient cut.
            let steps = Int(style.glowDepth)
            for i in 1...steps {
                let t = CGFloat(i) / CGFloat(steps)
                fill(style.thickness + CGFloat(i), color: style.color.withAlphaComponent(1.4 * (1 - t) / CGFloat(steps)))
            }
        }
        let line = style.glow ? style.color.blended(withFraction: 0.22, of: .white) ?? style.color : style.color
        fill(style.thickness, color: line)
    }

    func render(_ direction: GazeDirection, style: GazeMonitorStyle, distance: CGFloat?,
                steady: Bool, preview: Bool) {
        if lastStyle != style || bounds.size != lastSize || edge != direction {
            // Both ends fade independently of active neighbors, including while blinking.
            let horizontal = direction == .behind
            let mask = CAGradientLayer()
            mask.frame = bounds
            mask.startPoint = horizontal ? CGPoint(x: 0, y: 0.5) : CGPoint(x: 0.5, y: 0)
            mask.endPoint = horizontal ? CGPoint(x: 1, y: 0.5) : CGPoint(x: 0.5, y: 1)
            let length = horizontal ? bounds.width : bounds.height
            let gap = min(0.1, style.thickness / max(1, length))
            let fade = min(0.38, max(42, 4 * (style.thickness + 2)) / max(1, length))
            let stops: [CGFloat] = [0, 0.2, 0.4, 0.6, 0.8, 1]
            let points = stops.map { gap + $0 * (fade - gap) }
            mask.locations = (points + points.reversed().map { 1 - $0 }).map { NSNumber(value: Double($0)) }
            let ramp = stops.map { NSColor.black.withAlphaComponent($0 * $0 * (3 - 2 * $0)).cgColor }
            mask.colors = ramp + ramp.reversed()
            layer?.mask = mask
            lastStyle = style
            lastSize = bounds.size
            edge = direction
            needsDisplay = true
        }
        if let layer {
            blinkBand = style.cadence.apply(to: layer, distance: distance, previous: blinkBand,
                                           reduceMotion: steady, variesStrength: style.variesStrength, preview: preview)
        }
    }
}

private final class GazeMonitorEdgePanel: NSPanel {
    private let stripe = GazeStripe()

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        contentView = stripe
    }

    func display(on screen: CGRect, direction: GazeDirection, style: GazeMonitorStyle,
                 distance: CGFloat, reduceMotion: Bool, preview: Bool) {
        let rect = GazeStripe.edgeFrame(in: screen, direction: direction, style: style)
        if frame != rect { setFrame(rect, display: false) }
        stripe.render(direction, style: style, distance: distance, steady: reduceMotion, preview: preview)
        if !isVisible { orderFrontRegardless() }
    }
}

private final class GazeMonitorBorders {
    private struct Edge: Hashable {
        let screen: String
        let direction: GazeDirection
    }

    private let defaults: UserDefaults
    private var panels: [Edge: GazeMonitorEdgePanel] = [:]
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func update(distances: [GazeDirection: CGFloat], preview: [GazeDirection: CGFloat]? = nil) {
        // Never replace an actual directional warning with a simulated one.
        let active = GazeAlertPresentation.selected(in: defaults).showsMonitor
            ? (distances.isEmpty ? preview ?? [:] : distances) : [:]
        var visible: Set<Edge> = []
        if !active.isEmpty {
            let screens = GazeMonitorPreferences.selectedScreens(in: defaults, screens: NSScreen.screens)
            let style = GazeMonitorStyle(defaults: defaults)
            let reduced = GazeBlinkCadence.steady(in: defaults) || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            for screen in screens {
                let id = GazeMonitorPreferences.id(for: screen)
                for (direction, distance) in active {
                    let edge = Edge(screen: id, direction: direction)
                    let panel = panels[edge] ?? GazeMonitorEdgePanel()
                    panels[edge] = panel
                    visible.insert(edge)
                    panel.display(on: screen.frame, direction: direction, style: style,
                                  distance: distance, reduceMotion: reduced, preview: distances.isEmpty)
                }
            }
        }
        for key in panels.keys.filter({ !visible.contains($0) }) {
            panels.removeValue(forKey: key)?.orderOut(nil)
        }
    }
}

private final class PreviewSlider: NSSlider {
    var tracking: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        tracking?(true)
        defer { tracking?(false) }
        super.mouseDown(with: event)
    }
}

private final class GazeSettingsPanel: NSPanel, NSWindowDelegate, NSTextFieldDelegate {
    private let defaults: UserDefaults
    private let mode = NSSegmentedControl(labels: ["작은 알리미", "모니터", "둘 다"], trackingMode: .selectOne, target: nil, action: nil)
    private let enabled = NSSwitch()
    private let status = NSTextField(labelWithString: "")
    private let targetPicker = NSPopUpButton()
    private let colorWell = NSColorWell()
    private let glow = NSButton(checkboxWithTitle: "네온 빛 번짐", target: nil, action: nil)
    private let thickness = PreviewSlider()
    private let inset = PreviewSlider()
    private let thicknessValue = NSTextField(labelWithString: "")
    private let insetValue = NSTextField(labelWithString: "")
    private let borderMotion = NSSegmentedControl(labels: ["거리별 깜빡임", "계속 켜짐"], trackingMode: .selectOne, target: nil, action: nil)
    private let strength = NSButton(checkboxWithTitle: "모니터", target: nil, action: nil)
    private let badgeStrength = NSButton(checkboxWithTitle: "작은 알리미", target: nil, action: nil)
    private let bandTitle = NSTextField(labelWithString: "")
    private let resetBand = NSButton(title: "이 구간 초기화", target: nil, action: nil)
    private let opacitySlider = PreviewSlider()
    private let speedSlider = PreviewSlider()
    private let opacityValue = NSTextField(labelWithString: "")
    private let speedValue = NSTextField(labelWithString: "")
    private let speedHint = NSTextField(labelWithString: "")
    private let faster = NSTextField(labelWithString: "빠르게")
    private let showDirections = NSButton(checkboxWithTitle: "방향 테두리", target: nil, action: nil)
    private let iconPicker = NSPopUpButton()
    private let customIcon = NSTextField(string: "")
    private let distancePicker = NSPopUpButton()
    private let effectPicker = NSPopUpButton()
    private let replay = NSButton(title: "다시 재생", target: nil, action: nil)

    private let monitorGroup = NSView()
    private let badgeGroup = NSView()
    private let commonGroup = NSView()
    private let previewGroup = NSView()
    private let display = NSView()
    private let badge = GazeBadgeView()
    private var stripes: [GazeDirection: GazeStripe] = [:]
    private let distance = NSTextField(labelWithString: "")
    private let readout = NSTextField(labelWithString: "")
    private let examples = NSSegmentedControl(labels: ["왼쪽", "바로 뒤", "오른쪽"], trackingMode: .selectAny, target: nil, action: nil)
    private let circleExamples = NSSegmentedControl(labels: GazeSector.allCases.map(\.title),
                                                     trackingMode: .selectAny, target: nil, action: nil)
    private let previewDistance = PreviewSlider()
    private let presets = [1.0, 2.0, 4.0, 7.0, 12.0]
    private var samples: [NSButton] = []
    private let play = NSButton(title: "다가오기 재생", target: nil, action: nil)
    private let pin = NSButton(checkboxWithTitle: "화면에 유지", target: nil, action: nil)
    private let previewButton = NSButton(title: "화면에서 보기", target: nil, action: nil)
    private let previewStatus = NSTextField(labelWithString: "")
    private var previewEnd: Timer?
    private var playback: Timer?
    private var dragging = false
    private var selectedBand: Int {
        GazeBlinkCadence.band(for: CGFloat(previewDistance.doubleValue), keeping: nil)
    }
    private var connected = false
    private var realWarning = false
    private(set) var screenExample: [GazeDirection: CGFloat]?
    var onChange: (() -> Void)?
    var onToggle: (() -> Void)?

    private var presentation: GazeAlertPresentation { GazeAlertPresentation.selected(in: defaults) }
    private var steady: Bool {
        GazeBlinkCadence.steady(in: defaults) || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init(contentRect: NSRect(x: 0, y: 0, width: 728, height: 454),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "시선 알리미 설정"
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        delegate = self

        func place(_ view: NSView, _ parent: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            view.frame = NSRect(x: x, y: parent.bounds.height - y - h, width: w, height: h)
            parent.addSubview(view)
        }
        func label(_ text: String, _ parent: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat = 96, bold: Bool = false) {
            let field = NSTextField(labelWithString: text)
            field.font = .systemFont(ofSize: 13, weight: bold ? .semibold : .regular)
            place(field, parent, x, y, w, 19)
        }
        func connect(_ control: NSControl, _ action: Selector, _ name: String) {
            control.target = self
            control.action = action
            control.setAccessibilityLabel(name)
        }
        let content = contentView!
        let header = NSView()
        place(header, content, 0, 0, 728, 65)
        header.autoresizingMask = [.minYMargin]
        label("표시 방식", header, 22, 23, bold: true)
        connect(mode, #selector(changeModeSelection), "시선 알리미 표시 방식")
        mode.selectedSegment = presentation.rawValue
        for i in 0..<3 { mode.setWidth(92, forSegment: i) }
        place(mode, header, 106, 17, 286, 29)
        label("시선 알리미", header, 436, 11, bold: true)
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        place(status, header, 436, 33, 220, 17)
        connect(enabled, #selector(toggleAlert), "시선 알리미 켜기 또는 끄기")
        enabled.toolTip = "알리미를 켜면 카메라로 감지합니다. 미리보기에는 카메라가 필요 없어요."
        place(enabled, header, 663, 19, 42, 26)
        let divider = NSBox()
        divider.boxType = .separator
        place(divider, header, 22, 62, 684, 1)

        for group in [monitorGroup, badgeGroup, commonGroup, previewGroup] { content.addSubview(group) }
        monitorGroup.setFrameSize(NSSize(width: 372, height: 184))
        badgeGroup.setFrameSize(NSSize(width: 372, height: 161))
        commonGroup.setFrameSize(NSSize(width: 372, height: 246))
        previewGroup.setFrameSize(NSSize(width: 296, height: 374))

        let style = GazeMonitorStyle(defaults: defaults)
        label("모니터 테두리", monitorGroup, 0, 0, 200, bold: true)
        label("표시할 화면", monitorGroup, 0, 37)
        connect(targetPicker, #selector(changeTarget), "알림을 표시할 모니터")
        place(targetPicker, monitorGroup, 84, 31, 286, 28)
        label("색상", monitorGroup, 0, 76)
        connect(colorWell, #selector(changeColor), "모니터 테두리 색상")
        colorWell.colorWellStyle = .minimal
        colorWell.color = style.color
        colorWell.isContinuous = true
        place(colorWell, monitorGroup, 88, 70, 56, 28)
        connect(glow, #selector(changeGlow), "네온 빛 번짐")
        glow.state = style.glow ? .on : .off
        place(glow, monitorGroup, 162, 73, 198, 23)
        for (slider, valueLabel, range, value, name, y) in [
            (thickness, thicknessValue, GazeMonitorStyle.thicknessRange, style.thickness, "두께", CGFloat(110)),
            (inset, insetValue, GazeMonitorStyle.insetRange, style.inset, "가장자리 간격", CGFloat(148))
        ] {
            label(name, monitorGroup, 0, y + 3)
            connect(slider, #selector(changeGeometry(_:)), slider === thickness ? "테두리 두께" : "화면 가장자리 간격")
            slider.minValue = Double(range.lowerBound)
            slider.maxValue = Double(range.upperBound)
            slider.doubleValue = Double(value)
            slider.toolTip = slider === inset ? "0pt로 맞추면 화면 끝에 붙습니다." : "모니터 테두리 두께"
            place(slider, monitorGroup, 86, y, 228, 23)
            valueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            valueLabel.alignment = .right
            place(valueLabel, monitorGroup, 315, y + 3, 52, 18)
        }
        label("작은 알리미", badgeGroup, 0, 0, 150, bold: true)
        connect(showDirections, #selector(toggleDirections), "작은 알리미에 방향 표시")
        showDirections.state = GazeDirection.enabled(in: defaults) ? .on : .off
        place(showDirections, badgeGroup, 259, -2, 112, 23)
        label("아이콘", badgeGroup, 0, 37)
        iconPicker.addItems(withTitles: GazeIcon.allCases.map(\.title))
        iconPicker.selectItem(at: GazeIcon.selected(in: defaults).rawValue)
        connect(iconPicker, #selector(changeIcon), "알리미 아이콘")
        place(iconPicker, badgeGroup, 84, 31, 146, 28)
        customIcon.stringValue = defaults.string(forKey: GazeIcon.customPreference) ?? ""
        customIcon.placeholderString = "이모지 한 글자"
        customIcon.setAccessibilityLabel("직접 입력한 아이콘")
        customIcon.delegate = self
        place(customIcon, badgeGroup, 240, 34, 126, 22)
        label("거리 표시", badgeGroup, 0, 76)
        distancePicker.addItems(withTitles: GazeDistanceDisplay.allCases.map(\.title))
        distancePicker.selectItem(at: GazeDistanceDisplay.selected(in: defaults).rawValue)
        connect(distancePicker, #selector(changeDistanceDisplay), "알리미 거리 표시")
        place(distancePicker, badgeGroup, 84, 70, 183, 28)
        label("인원 증가 시", badgeGroup, 0, 115)
        for effect in GazeAlertEffect.allCases {
            effectPicker.addItem(withTitle: effect.title)
            effectPicker.lastItem?.tag = effect.rawValue
            effectPicker.lastItem?.toolTip = effect.detail
        }
        effectPicker.selectItem(withTag: GazeAlertEffect.selected(in: defaults).rawValue)
        connect(effectPicker, #selector(changeEffect), "감지 인원 증가 효과")
        place(effectPicker, badgeGroup, 84, 109, 183, 28)
        connect(replay, #selector(replayEffect), "인원 증가 효과 다시 재생")
        place(replay, badgeGroup, 274, 109, 96, 28)

        label("방향별 효과", commonGroup, 0, 0, 180, bold: true)
        label("테두리 동작", commonGroup, 0, 38)
        connect(borderMotion, #selector(changeMotion), "방향 테두리 동작")
        borderMotion.selectedSegment = GazeBlinkCadence.steady(in: defaults) ? 1 : 0
        for i in 0..<2 { borderMotion.setWidth(138, forSegment: i) }
        place(borderMotion, commonGroup, 84, 31, 286, 29)
        label("거리별 진하기", commonGroup, 0, 76)
        connect(strength, #selector(changeStrength(_:)), "모니터 거리별 진하기")
        strength.state = style.variesStrength ? .on : .off
        place(strength, commonGroup, 87, 73, 116, 23)
        connect(badgeStrength, #selector(changeStrength(_:)), "작은 알리미 거리별 진하기")
        badgeStrength.state = defaults.bool(forKey: GazeBlinkCadence.badgeStrengthKey) ? .on : .off
        badgeStrength.toolTip = "끄면 작은 알리미의 방향 테두리는 거리와 관계없이 100%로 표시됩니다."
        place(badgeStrength, commonGroup, 204, 73, 164, 23)

        let rule = NSBox()
        rule.boxType = .separator
        place(rule, commonGroup, 0, 108, 366, 1)
        bandTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        place(bandTitle, commonGroup, 0, 124, 250, 20)
        connect(resetBand, #selector(resetSelectedBand), "선택한 구간 진하기와 속도 초기화")
        place(resetBand, commonGroup, 253, 118, 117, 29)
        for (slider, value, title, limits, y) in [
            (opacitySlider, opacityValue, "진하기", GazeBlinkCadence.percentRange, CGFloat(155)),
            (speedSlider, speedValue, "깜빡임 속도", GazeBlinkCadence.intervalRange, CGFloat(194))
        ] {
            label(title, commonGroup, 0, y + 3)
            connect(slider, #selector(changeLevel(_:)), title)
            slider.minValue = limits.lowerBound
            slider.maxValue = limits.upperBound
            place(slider, commonGroup, 86, y, 215, 23)
            value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            value.alignment = .right
            place(value, commonGroup, 303, y + 3, 65, 18)
        }
        for field in [speedHint, faster] {
            field.font = .systemFont(ofSize: 11)
            field.textColor = .secondaryLabelColor
        }
        place(speedHint, commonGroup, 87, 218, 282, 17)
        place(faster, commonGroup, 267, 218, 42, 17)

        label("미리보기", previewGroup, 12, 0, 120, bold: true)
        connect(play, #selector(togglePlayback), "다가오는 모습 재생 또는 정지")
        place(play, previewGroup, 151, -5, 133, 28)
        display.wantsLayer = true
        display.layer?.cornerRadius = 10
        display.layer?.masksToBounds = true
        display.layer?.backgroundColor = NSColor(srgbRed: 0.115, green: 0.138, blue: 0.18, alpha: 1).cgColor
        place(display, previewGroup, 12, 34, 270, 138)
        for direction in GazeDirection.allCases {
            let stripe = GazeStripe()
            stripes[direction] = stripe
            display.addSubview(stripe)
        }
        display.addSubview(badge)
        for field in [distance, readout] {
            field.alignment = .center
            field.textColor = .white
            display.addSubview(field)
        }
        distance.font = .monospacedDigitSystemFont(ofSize: 24, weight: .semibold)
        readout.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        connect(examples, #selector(changeExample), "미리보기 방향")
        for i in 0..<3 {
            examples.setWidth(87, forSegment: i)
            examples.setSelected(true, forSegment: i)
        }
        place(examples, previewGroup, 10, 184, 274, 28)
        connect(circleExamples, #selector(changeExample), "원형 미리보기 방향")
        circleExamples.font = .systemFont(ofSize: 11)
        for (i, width) in [46, 54, 55, 62, 48].enumerated() {
            circleExamples.setWidth(CGFloat(width), forSegment: i)
        }
        circleExamples.setSelected(true, forSegment: GazeSector.leftRear.rawValue)
        circleExamples.setSelected(true, forSegment: GazeSector.right.rawValue)
        place(circleExamples, previewGroup, 10, 184, 274, 28)
        connect(previewDistance, #selector(changeExample), "미리보기 예시 거리")
        previewDistance.minValue = 0.5
        previewDistance.maxValue = 15
        previewDistance.doubleValue = 4
        label("예시 거리", previewGroup, 12, 226, 65)
        place(previewDistance, previewGroup, 79, 223, 203, 23)
        for (index, meters) in presets.enumerated() {
            let step = NSButton(title: "\(Int(meters))m", target: self, action: #selector(jumpToDistance(_:)))
            step.tag = index
            step.isBordered = false
            step.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            step.wantsLayer = true
            step.layer?.cornerRadius = 6
            step.setAccessibilityLabel("\(Int(meters))미터에서 미리보기")
            place(step, previewGroup, 12 + CGFloat(index) * 55, 252, 50, 26)
            samples.append(step)
        }
        for slider in [thickness, inset, previewDistance, opacitySlider, speedSlider] {
            slider.isContinuous = true
            slider.tracking = { [weak self] held in
                self?.dragging = held
                self?.adjust()
            }
        }
        connect(previewButton, #selector(togglePreview), "화면 미리보기 시작 또는 종료")
        place(previewButton, previewGroup, 9, 296, 145, 29)
        connect(pin, #selector(togglePin), "화면에 미리보기 유지")
        place(pin, previewGroup, 172, 299, 116, 23)
        previewStatus.font = .systemFont(ofSize: 11)
        previewStatus.textColor = .secondaryLabelColor
        previewStatus.alignment = .center
        previewStatus.maximumNumberOfLines = 2
        previewStatus.cell?.wraps = true
        place(previewStatus, previewGroup, 5, 329, 284, 38)
        layoutGroups()
        refreshScreens()
        center()
    }

    private func layoutGroups() {
        let both = presentation == .both
        let height: CGFloat = both ? 688 : 548
        let top = frame.maxY
        setContentSize(NSSize(width: 728, height: height))
        setFrameTopLeftPoint(NSPoint(x: frame.minX, y: top))
        monitorGroup.isHidden = !presentation.showsMonitor
        badgeGroup.isHidden = !presentation.showsBadge
        monitorGroup.setFrameOrigin(NSPoint(x: 22, y: height - 82 - 184))
        badgeGroup.setFrameOrigin(NSPoint(x: 22, y: height - (both ? 277 : 82) - 161))
        commonGroup.setFrameOrigin(NSPoint(x: 22, y: 10))
        previewGroup.setFrameOrigin(NSPoint(x: 424, y: (height - 374) / 2 - 27))
        previewStatus.setFrameOrigin(NSPoint(x: 5, y: presentation.showsMonitor ? 7 : 32))
        strength.isHidden = monitorGroup.isHidden
        badgeStrength.isHidden = badgeGroup.isHidden
        badgeStrength.setFrameOrigin(NSPoint(x: both ? 204 : 87, y: badgeStrength.frame.minY))
        if monitorGroup.isHidden { colorWell.deactivate() }
    }

    func present() {
        refreshScreens()
        makeKeyAndOrderFront(nil)
        render()
    }

    func refreshScreens() {
        let chosen = GazeMonitorPreferences.target(in: defaults)
        let screens = NSScreen.screens
        var options = [(GazeMonitorPreferences.primary, "주 모니터"), (GazeMonitorPreferences.all, "모든 모니터")]
        options += screens.enumerated().map { i, screen in
            (GazeMonitorPreferences.id(for: screen), "\(i + 1) · \(screen.localizedName)")
        }
        if !options.contains(where: { $0.0 == chosen }) { options.append((chosen, "선택한 모니터 · 연결 안 됨")) }
        targetPicker.removeAllItems()
        for (id, name) in options {
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.representedObject = id
            targetPicker.menu?.addItem(item)
        }
        if let i = options.firstIndex(where: { $0.0 == chosen }) { targetPicker.selectItem(at: i) }
        connected = !GazeMonitorPreferences.selectedScreens(in: defaults, screens: screens).isEmpty
        if !connected { endScreenPreview() }
        refreshHint()
    }

    func updateStatus(active: Bool, detail: String, warning: Bool) {
        if enabled.state != (active ? .on : .off) { enabled.state = active ? .on : .off }
        let text = active ? detail : "꺼짐 · 켜면 카메라로 감지합니다"
        if status.stringValue != text { status.stringValue = text }
        if realWarning != warning {
            realWarning = warning
            refreshHint()
        }
    }

    private var previewsCircle: Bool {
        presentation.showsBadge && GazeIcon.selected(in: defaults).symbol(in: defaults).isEmpty
    }

    private var sample: [GazeSector: CGFloat] {
        let control = previewsCircle ? circleExamples : examples
        let directions = previewsCircle ? GazeSector.allCases : GazeSector.coarse
        var result: [GazeSector: CGFloat] = [:]
        for (i, direction) in directions.enumerated() where control.isSelected(forSegment: i) {
            result[direction] = CGFloat(previewDistance.doubleValue)
        }
        return result
    }

    private func render() {
        let mode = presentation
        let meters = CGFloat(previewDistance.doubleValue)
        examples.isHidden = previewsCircle
        circleExamples.isHidden = !previewsCircle
        let sectors = sample
        let distances = GazeSector.grouped(sectors)
        let style = GazeMonitorStyle(defaults: defaults, scale: 0.4)
        let directionOn = showDirections.state == .on
        let usesBorder = mode.showsMonitor || directionOn
        let band = selectedBand
        let badgeVaries = badgeStrength.state == .on
        let varies = (mode.showsMonitor && style.variesStrength) || (mode.showsBadge && directionOn && badgeVaries)
        let pct = Int((100 * style.cadence.opacity(for: band, varies: varies)).rounded())
        let motion = steady ? "계속 켜짐" : String(format: "%.2f초 간격", style.cadence.period(for: band))
        let distanceText = String(format: "%.1fm", meters)
        distance.stringValue = distanceText
        distance.isHidden = mode.showsBadge
        distance.frame = CGRect(x: 0, y: 58, width: 270, height: 34)
        let split = mode == .both && directionOn && badgeVaries != style.variesStrength
        let strengthText = split ? "알리미 \(badgeVaries ? pct : 100)% · 화면 \(style.variesStrength ? pct : 100)%" : "진하기 \(pct)%"
        let summary = usesBorder ? "\(strengthText) · \(motion)" : "방향 테두리 꺼짐"
        readout.stringValue = (mode.showsBadge ? distanceText + " · " : "") + summary
        // Leave the bottom edge clear for the rear warning, even at maximum inset.
        let readoutY: CGFloat = mode == .both ? 104 : (mode.showsBadge ? 17 : 38)
        readout.frame = CGRect(x: 8, y: readoutY, width: 254, height: 17)
        previewDistance.setAccessibilityValueDescription(distanceText + " · " + summary)
        for (direction, stripe) in stripes {
            stripe.frame = GazeStripe.edgeFrame(in: display.bounds, direction: direction, style: style)
            stripe.render(direction, style: style, distance: mode.showsMonitor ? distances[direction] : nil, steady: steady, preview: true)
        }
        let icon = GazeIcon.selected(in: defaults)
        let format = GazeDistanceDisplay.selected(in: defaults)
        badge.isHidden = !mode.showsBadge
        badge.setFrameSize(format.size)
        badge.update(count: sectors.count, status: "", icon: icon.symbol(in: defaults), distanceDisplay: format,
                     nearestDistance: meters, sectorDistances: sectors, showBorders: directionOn && mode.showsBadge,
                     steadyBorder: steady, variesStrength: badgeVaries, cadence: style.cadence, preview: true)
        // Anchor the full badge frame so changing distance labels never shifts the count.
        badge.setFrameOrigin(NSPoint(x: display.bounds.midX - badge.bounds.midX,
                                     y: (mode == .both ? 62 : 77) - badge.bounds.midY))
        customIcon.isHidden = icon != .custom
        replay.isEnabled = GazeAlertEffect.selected(in: defaults) != .off
        thicknessValue.stringValue = "\(Int(thickness.doubleValue.rounded()))pt"
        insetValue.stringValue = "\(Int(inset.doubleValue.rounded()))pt"
        badgeStrength.isEnabled = directionOn
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        borderMotion.isEnabled = usesBorder && !reduceMotion
        borderMotion.selectedSegment = steady ? 1 : 0
        borderMotion.toolTip = reduceMotion ? "Mac에서 동작 줄이기가 켜져 있어요." : nil
        bandTitle.stringValue = "\(Int(presets[band]))m 구간 · " + GazeBlinkCadence.rangeTitle(band)
        resetBand.isEnabled = style.cadence.customized(band)
        let percent = Int((style.cadence.opacity(for: band, varies: true) * 100).rounded())
        let interval = style.cadence.period(for: band)
        opacitySlider.isEnabled = varies
        speedSlider.isEnabled = usesBorder && !steady
        faster.isHidden = !speedSlider.isEnabled
        if !usesBorder { speedHint.stringValue = "작은 알리미의 방향 테두리를 켜세요." }
        else if reduceMotion { speedHint.stringValue = "Mac에서 동작 줄이기가 켜져 있어요." }
        else if steady { speedHint.stringValue = "‘거리별 깜빡임’을 선택하면 속도를 바꿀 수 있어요." }
        else { speedHint.stringValue = "느리게" }
        opacitySlider.doubleValue = varies ? Double(percent) : 100
        speedSlider.doubleValue = speedSlider.maxValue + speedSlider.minValue - interval
        opacityValue.stringValue = varies ? "\(percent)%" : "100%"
        speedValue.stringValue = String(format: "%.2f초", interval)
        opacityValue.textColor = opacitySlider.isEnabled ? .labelColor : .disabledControlTextColor
        speedValue.textColor = speedSlider.isEnabled ? .labelColor : .disabledControlTextColor
        opacitySlider.setAccessibilityValueDescription(opacityValue.stringValue)
        speedSlider.setAccessibilityValueDescription(speedValue.stringValue + "마다 한 번")
        opacitySlider.toolTip = varies ? "거리별 진하기를 켠 곳에 적용됩니다." : "거리별 진하기를 적용할 곳을 선택하세요."
        speedSlider.toolTip = steady ? "거리별 깜빡임을 선택하면 속도를 바꿀 수 있어요." : "오른쪽으로 갈수록 더 자주 깜빡입니다."
        let distanceMatters = (format != .hidden && mode.showsBadge) || (usesBorder && (!steady || varies))
        if !distanceMatters && playback != nil { stopPlayback() }
        play.isEnabled = distanceMatters
        previewDistance.isEnabled = distanceMatters
        let sampleColor = mode.showsMonitor && (style.variesStrength || !varies) ? style.color : GazeMonitorPreferences.defaultColor
        for step in samples {
            let sampleBand = GazeBlinkCadence.band(for: presets[step.tag], keeping: nil)
            let alpha = style.cadence.opacity(for: sampleBand, varies: varies)
            let background = NSColor(calibratedWhite: 0.12, alpha: 1).blended(
                withFraction: CGFloat(alpha), of: sampleColor) ?? sampleColor
            let rgb = background.usingColorSpace(.sRGB) ?? sampleColor
            let luma = rgb.redComponent * 0.299 + rgb.greenComponent * 0.587 + rgb.blueComponent * 0.114
            step.layer?.backgroundColor = rgb.cgColor
            step.contentTintColor = luma > 0.46 ? .black : .white
            step.layer?.borderColor = NSColor.labelColor.cgColor
            step.layer?.borderWidth = sampleBand == band && distanceMatters ? 1.5 : 0
            step.isEnabled = distanceMatters
            step.toolTip = GazeBlinkCadence.rangeTitle(sampleBand) + String(format: " · 진하기 %d%% · %.2f초",
                Int((100 * alpha).rounded()), style.cadence.period(for: sampleBand))
        }
        refreshHint()
    }

    private func refreshHint() {
        let available = presentation.showsMonitor && connected
        previewButton.isHidden = !presentation.showsMonitor
        pin.isHidden = previewButton.isHidden
        previewButton.isEnabled = available
        pin.isEnabled = available
        previewButton.title = screenExample == nil ? "화면에서 보기" : "미리보기 종료"
        previewStatus.textColor = .secondaryLabelColor
        if !presentation.showsMonitor {
            if showDirections.state == .off { previewStatus.stringValue = "방향 테두리를 켜면 거리별 효과를 볼 수 있어요." }
            else if previewsCircle { previewStatus.stringValue = "원 아래쪽이 바로 뒤예요. 방향을 여러 개 선택해 보세요." }
            else { previewStatus.stringValue = "아이콘 없음을 고르면 원에서 다섯 방향을 볼 수 있어요." }
        } else if !available {
            previewStatus.stringValue = "선택한 모니터가 연결되지 않았어요.\n표시할 화면을 다시 선택하세요."
            previewStatus.textColor = .systemOrange
        } else if realWarning {
            previewStatus.stringValue = "실제 시선 감지 중 · 화면에는 실제 경고가 표시됩니다."
            previewStatus.textColor = .systemOrange
        } else if screenExample != nil {
            if pin.state == .on { previewStatus.stringValue = "화면 미리보기 유지 중 · 창을 닫으면 종료됩니다." }
            else if playback != nil { previewStatus.stringValue = "다가오는 모습 재생 중 · 12m에서 1m까지" }
            else { previewStatus.stringValue = "화면 미리보기 중 · 조절을 멈추면 3초 뒤 종료됩니다." }
            previewStatus.textColor = .labelColor
        } else {
            previewStatus.stringValue = "설정을 바꾸면 선택한 화면에서 바로 볼 수 있어요."
        }
    }

    private func endScreenPreview() {
        previewEnd?.invalidate()
        previewEnd = nil
        screenExample = nil
        pin.state = .off
        refreshHint()
    }

    private func showSample() {
        previewEnd?.invalidate()
        if presentation.showsMonitor && connected && isVisible {
            screenExample = GazeSector.grouped(sample)
            if !dragging && pin.state != .on && playback == nil {
                previewEnd = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
                    self?.endScreenPreview()
                    self?.onChange?()
                }
            }
        } else {
            endScreenPreview()
        }
        render()
        onChange?()
    }

    private func stopPlayback() {
        playback?.invalidate()
        playback = nil
        play.title = "다가오기 재생"
    }

    private func adjust() {
        stopPlayback()
        showSample()
    }

    @objc private func togglePlayback() {
        if playback != nil { adjust(); return }
        play.title = "여기서 멈추기"
        playStep(presets.count - 1)
    }

    private func playStep(_ index: Int) {
        previewDistance.doubleValue = presets[index]
        if index > 0 {
            let period = GazeBlinkCadence(defaults: defaults).period(for: selectedBand)
            let delay = steady ? 1.15 : max(1.15, period + 0.1)
            playback = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                self?.playStep(index - 1)
            }
        } else {
            stopPlayback()
        }
        showSample()
    }

    @objc private func togglePreview() {
        if screenExample == nil { showSample() }
        else {
            stopPlayback()
            endScreenPreview()
            onChange?()
        }
    }

    @objc private func togglePin() {
        if pin.state == .on { showSample() }
        else { togglePreview() }
    }

    @objc private func toggleAlert() {
        stopPlayback()
        endScreenPreview()
        onToggle?()
    }

    @objc private func changeModeSelection() {
        defaults.set(mode.selectedSegment, forKey: GazeAlertPresentation.preference)
        layoutGroups()
        adjust()
    }

    @objc private func changeGlow() {
        defaults.set(glow.state == .on, forKey: GazeMonitorStyle.glowKey)
        adjust()
    }

    @objc private func changeStrength(_ sender: NSButton) {
        let key = sender === badgeStrength ? GazeBlinkCadence.badgeStrengthKey : GazeBlinkCadence.strengthKey
        defaults.set(sender.state == .on, forKey: key)
        stopPlayback()
        if sender.state == .on && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            togglePlayback()
        } else { showSample() }
    }

    @objc private func changeMotion() {
        defaults.set(borderMotion.selectedSegment == 1, forKey: GazeBlinkCadence.steadyKey)
        adjust()
    }

    @objc private func changeLevel(_ sender: NSSlider) {
        guard sender.isEnabled else { return }
        if sender === opacitySlider {
            GazeBlinkCadence.save(selectedBand, percent: sender.doubleValue, in: defaults)
        } else {
            // A faster blink has a shorter period. Keep faster values on the right.
            let seconds = sender.maxValue + sender.minValue - sender.doubleValue
            GazeBlinkCadence.save(selectedBand, period: (seconds * 100).rounded() / 100, in: defaults)
        }
        adjust()
    }

    @objc private func resetSelectedBand() {
        GazeBlinkCadence.save(selectedBand, in: defaults)
        adjust()
    }

    @objc private func changeGeometry(_ sender: NSSlider) {
        let key = sender === thickness ? GazeMonitorStyle.thicknessKey : GazeMonitorStyle.insetKey
        defaults.set(Int(sender.doubleValue.rounded()), forKey: key)
        adjust()
    }

    @objc private func changeTarget() {
        guard let id = targetPicker.selectedItem?.representedObject as? String else { return }
        defaults.set(id, forKey: GazeMonitorPreferences.targetKey)
        connected = !GazeMonitorPreferences.selectedScreens(in: defaults, screens: NSScreen.screens).isEmpty
        adjust()
    }

    @objc private func changeColor() {
        guard let rgb = colorWell.color.usingColorSpace(.sRGB) else { return }
        defaults.set([rgb.redComponent, rgb.greenComponent, rgb.blueComponent], forKey: GazeMonitorPreferences.colorKey)
        adjust()
    }

    @objc private func changeIcon() {
        defaults.set(iconPicker.indexOfSelectedItem, forKey: GazeIcon.preference)
        if screenExample != nil { adjust() }
        else { render(); onChange?() }
        if GazeIcon.selected(in: defaults) == .custom { makeFirstResponder(customIcon) }
    }

    @objc private func changeDistanceDisplay() {
        defaults.set(distancePicker.indexOfSelectedItem, forKey: GazeDistanceDisplay.preference)
        if playback != nil { adjust() }
        else { render(); onChange?() }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === customIcon else { return }
        defaults.set(GazeIcon.composedCharacter(customIcon.stringValue), forKey: GazeIcon.customPreference)
        if screenExample != nil { adjust() }
        else { render(); onChange?() }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard notification.object as? NSTextField === customIcon else { return }
        customIcon.stringValue = GazeIcon.composedCharacter(customIcon.stringValue)
    }

    @objc private func toggleDirections() {
        defaults.set(showDirections.state == .on, forKey: GazeDirection.preference)
        adjust()
    }

    @objc private func jumpToDistance(_ sender: NSButton) {
        previewDistance.doubleValue = presets[sender.tag]
        adjust()
    }

    @objc private func changeExample() {
        if sample.isEmpty {
            if previewsCircle { circleExamples.setSelected(true, forSegment: GazeSector.behind.rawValue) }
            else { examples.setSelected(true, forSegment: 1) }
        }
        adjust()
    }

    @objc private func changeEffect() {
        defaults.set(effectPicker.selectedTag(), forKey: GazeAlertEffect.preference)
        replayEffect()
    }

    @objc private func replayEffect() {
        render()
        badge.play(GazeAlertEffect.selected(in: defaults))
    }

    func windowWillClose(_ notification: Notification) {
        colorWell.deactivate()
        stopPlayback()
        endScreenPreview()
        badge.update(count: nil, status: "")
        for stripe in stripes.values { stripe.layer?.removeAnimation(forKey: "directionBlink") }
        onChange?()
    }
}

private final class ControlPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class MaskBar: NSObject {
    let panel: NSPanel
    let slider = NSSlider()
    let colorButton = NSButton()
    let sampleButton = NSButton()
    let spotlightButton = NSButton()
    let settingsButton = NSButton()
    let deleteButton = NSButton()
    let closeButton = NSButton()
    weak var owner: ShadeApp?
    weak var mask: Mask?
    private let barWidth: CGFloat = 330
    private let barHeight: CGFloat = 50

    init(owner: ShadeApp) {
        self.owner = owner
        panel = ControlPanel(contentRect: NSRect(x: 0, y: 0, width: 330, height: 50),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let content = NSView(frame: NSRect(x: 0, y: 0, width: barWidth, height: barHeight))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 0.96).cgColor
        content.layer?.cornerRadius = 12
        content.layer?.borderWidth = 1
        content.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.28).cgColor
        let buttons: [(NSButton, String, String, Selector)] = [
            (colorButton, "circle.fill", "가리개 배경색 선택", #selector(chooseBackground)),
            (sampleButton, "eyedropper", "화면에서 색 찍기", #selector(sampleBackground)),
            (spotlightButton, "cursorarrow.rays", "마우스 주변 밝게", #selector(toggleSpotlight)),
            (settingsButton, "gearshape", "가리개 설정", #selector(showSettings)),
            (deleteButton, "trash", "이 가리개 삭제", #selector(deleteMask)),
            (closeButton, "chevron.up", "조절 바 접기", #selector(closeBar))
        ]
        let start = barWidth - CGFloat(buttons.count) * 36 - 6
        slider.frame = CGRect(x: 16, y: 13, width: start - 26, height: 24)
        slider.minValue = 0.05
        slider.maxValue = 1
        slider.isContinuous = true
        slider.toolTip = "불투명도 · 오른쪽 끝은 선택한 색으로 완전히 가림"
        slider.setAccessibilityLabel("가리개 불투명도")
        slider.target = self
        slider.action = #selector(changeOpacity(_:))
        content.addSubview(slider)
        for (index, (button, symbol, tip, action)) in buttons.enumerated() {
            button.frame = CGRect(x: start + CGFloat(index) * 36, y: 9, width: 32, height: 32)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
            button.toolTip = tip
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 8
            button.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.09).cgColor
            button.contentTintColor = symbol == "trash" ? NSColor(calibratedRed: 1, green: 0.45, blue: 0.42, alpha: 1) : .white
            button.target = self
            button.action = action
            content.addSubview(button)
        }
        panel.contentView = content
    }

    func show(_ mask: Mask, frame: CGRect) {
        self.mask = mask
        if abs(slider.doubleValue - Double(mask.opacity)) > 0.001 { slider.doubleValue = Double(mask.opacity) }
        colorButton.contentTintColor = mask.color
        spotlightButton.contentTintColor = mask.spotlight ? .systemBlue : .white
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? frame
        let x = min(max(frame.maxX - barWidth - 4, visible.minX + 4), visible.maxX - barWidth - 4)
        let y = frame.maxY + barHeight + 6 <= visible.maxY - 4 ? frame.maxY + 6 : frame.maxY - barHeight - 4
        let barFrame = CGRect(x: x, y: y, width: barWidth, height: barHeight)
        if mask.controlOccluders.contains(where: { $0.intersects(barFrame) }) { hide(); return }
        if panel.frame != barFrame { panel.setFrame(barFrame, display: true) }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() { panel.orderOut(nil); mask = nil }

    @objc private func changeOpacity(_ sender: NSSlider) {
        guard let mask else { return }
        owner?.setOpacity(mask, value: sender.doubleValue)
    }
    @objc private func chooseBackground() { if let mask { owner?.chooseBackground(for: mask) } }
    @objc private func sampleBackground() { if let mask { owner?.sampleBackground(for: mask) } }
    @objc private func toggleSpotlight() { if let mask { owner?.toggleSpotlightFor(mask) } }
    @objc private func closeBar() { owner?.closeBar() }
    @objc private func deleteMask() { if let mask { owner?.deleteMask(mask) } }
    @objc private func showSettings() {
        guard let mask else { return }
        owner?.showSettings(for: mask, at: settingsButton)
    }
}

private final class MaskHandle: NSObject {
    let panel: NSPanel
    weak var owner: ShadeApp?
    weak var mask: Mask?
    private let size: CGFloat = 36

    init(owner: ShadeApp, mask: Mask) {
        self.owner = owner
        self.mask = mask
        panel = ControlPanel(contentRect: NSRect(x: 0, y: 0, width: 36, height: 36),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let button = ChipButton(frame: NSRect(x: 0, y: 0, width: 36, height: 36))
        button.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "가리개 조절 열기")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
        button.toolTip = "클릭해서 이 가리개 조절"
        button.isBordered = false
        button.contentTintColor = .white
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 0.96).cgColor
        button.layer?.cornerRadius = 10
        button.layer?.borderWidth = 1.5
        button.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.55).cgColor
        button.target = self
        button.action = #selector(openBar)
        panel.contentView = button
    }

    func place(near frame: CGRect) {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? frame
        let x = min(max(frame.maxX - size, visible.minX + 4), visible.maxX - size - 4)
        let y = frame.maxY + size + 4 <= visible.maxY - 4 ? frame.maxY + 4 : frame.maxY - size - 4
        let position = CGRect(x: x, y: y, width: size, height: size)
        if mask?.controlOccluders.contains(where: { $0.intersects(position) }) == true { hide(); return }
        if panel.frame != position { panel.setFrame(position, display: true) }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() { panel.orderOut(nil) }
    @objc private func openBar() { if let mask { owner?.toggleBar(for: mask) } }
}

private final class MenuSlider: NSSlider {
    var onValueChange: ((Double) -> Void)?

    override func sendAction(_ action: Selector?, to target: Any?) -> Bool {
        let handled = super.sendAction(action, to: target)
        onValueChange?(doubleValue)
        return handled
    }
}

private final class ShadeApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var masks: [Mask] = []
    private var selected: Mask?
    private var pipWindowID: Int?
    private weak var pipMask: Mask?
    private let pipDisabledKey = "chromePiPAutoDisabled"
    private let pipShadowKey = "chromePiPWideShadow"
    private weak var colorTarget: Mask?
    private let maskColorWell = NSColorWell()
    private let sampler = NSColorSampler()
    private let cameraGuard = CameraGuard()
    private var cameraPreview: CameraPreviewPanel?
    private var gazeCounter: GazeCounterPanel?
    private let gazeMonitorBorders = GazeMonitorBorders()
    private var gazeSettings: GazeSettingsPanel?
    private var maskTrackingPaused = false
    private var armedCount: Int { masks.count { $0.cameraTrackingEnabled } }
    private var coverTrackingRequested: Bool { !maskTrackingPaused && armedCount > 0 }
    private var cameraRequested: Bool {
        coverTrackingRequested || gazeCounter != nil || cameraPreview != nil || cameraGuard.isEnrolling
    }

    private var cameraSummary: String {
        guard cameraRequested else { return "카메라 꺼짐" }
        guard cameraGuard.isEnabled else { return cameraGuard.status }
        var users: [String] = []
        if gazeCounter != nil { users.append("시선 알리미") }
        if coverTrackingRequested { users.append("가리개 \(armedCount)개") }
        if cameraPreview != nil { users.append("미리보기") }
        if cameraGuard.isEnrolling { users.append("본인 등록") }
        return "사용 중 · " + users.joined(separator: " · ")
    }

    private var automaticCover = CoverSources.Status()
    private var lastCameraUpdate: CFTimeInterval?
    private var hidden = false
    private var timer: Timer?
    private var mouseTimer: Timer?
    private var hotKey: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private lazy var bar = MaskBar(owner: self)
    private var handles: [ObjectIdentifier: MaskHandle] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "◐"
        statusItem.button?.toolTip = "창 가리개"
        menu.delegate = self
        statusItem.menu = menu
        cameraGuard.onAutomaticCover = { [weak self] status in
            guard let self else { return }
            self.automaticCover = status
            self.lastCameraUpdate = self.cameraGuard.isEnabled ? CACurrentMediaTime() : nil
            self.applyCameraBoost()
            self.updateGazeCounter()
        }
        cameraGuard.onGesture = { [weak self] in self?.applyCameraBoost() }
        cameraGuard.onStatus = { [weak self] status in
            self?.statusItem.button?.toolTip = "창 가리개 · \(status)"
            self?.updateGazeCounter()
        }
        cameraGuard.onEnrollment = { [weak self] success in
            self?.syncCameraUse()
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = success ? "본인 얼굴을 지정했습니다" : "본인 얼굴을 등록하지 못했습니다"
            alert.informativeText = success ? "얼굴 특징만 이 Mac의 키체인에 보관합니다. 메뉴에서 언제든 다시 지정하거나 삭제할 수 있습니다." : "카메라 앞에서 혼자 정면을 보고 다시 시도해 주세요."
            alert.runModal()
        }
        cameraGuard.loadOwner()

        let mirror = Mask(target: .mirror, name: "아이폰 미러링")
        mirror.owner = self
        mirror.contentOnly = true
        mirror.opacity = CGFloat(UserDefaults.standard.double(forKey: "mirrorOpacity"))
        if mirror.opacity == 0 { mirror.opacity = 0.35 }
        masks.append(mirror)
        selected = mirror
        mouseTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in self?.refreshPointer() }
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            Unmanaged<ShadeApp>.fromOpaque(context).takeUnretainedValue().toggleAll()
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        let keyID = EventHotKeyID(signature: OSType(0x574E5348), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_D), UInt32(cmdKey | shiftKey), keyID,
                            GetApplicationEventTarget(), 0, &hotKey)
        refresh()
        if CommandLine.arguments.contains("--gaze-settings") { openGazeSettings() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        gazeSettings?.close()
        gazeMonitorBorders.update(distances: [:])
        cameraGuard.stop()
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        gazeSettings?.refreshScreens()
        updateGazeCounter()
    }

    private func scheduleRefresh(every interval: TimeInterval) {
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in self?.refresh() }
    }

    private func followPiP(_ windows: [ScreenWindow]) {
        let candidates = windows.filter(\.isChromePiP)
        let target = candidates.first { $0.id == pipWindowID } ?? candidates.first
        pipWindowID = target?.id
        if target != nil && pipMask == nil && !UserDefaults.standard.bool(forKey: pipDisabledKey) {
            addPiPMask()
        }
        scheduleRefresh(every: target != nil && pipMask?.enabled == true && !hidden ? 0.05 : 0.2)
    }

    @discardableResult
    private func addPiPMask() -> Mask {
        let mask = Mask(target: .chromePiP, name: "Chrome PiP")
        pipMask = mask
        mask.owner = self
        mask.coversPiPShadow = UserDefaults.standard.bool(forKey: pipShadowKey)
        let opacity = UserDefaults.standard.double(forKey: "chromePiPOpacity")
        if (0.05...1).contains(opacity) { mask.opacity = opacity }
        masks.append(mask)
        return mask
    }

    private func refresh() {
        updateGazeCounter()
        refreshMasks(windows: visibleWindows())
    }

    private func refreshMasks(windows: [ScreenWindow]) {
        followPiP(windows)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        for mask in masks {
            if hidden || !mask.enabled { mask.panel.orderOut(nil); continue }
            switch mask.target {
            case .floating:
                mask.controlOccluders = []
                if !mask.panel.isVisible { mask.panel.orderFrontRegardless() }
            case .mirror, .chromePiP, .window:
                let index = windows.firstIndex { window in
                    switch mask.target {
                    case .mirror:
                        return NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier == mirrorBundleID
                    case .chromePiP:
                        return window.id == pipWindowID
                    case .window(let id):
                        return window.id == id
                    case .floating:
                        return false
                    }
                }
                guard let index else {
                    if mask.target == .chromePiP {
                        mask.anchorFrame = nil
                        if mask.editing { mask.setEditing(false) }
                    }
                    mask.panel.orderOut(nil)
                    continue
                }
                let target = windows[index]
                mask.anchorFrame = cocoaFrame(target.frame, primaryHeight: primaryHeight)
                // Core Graphics lists windows front to back, including peers of the same app and level.
                let obstacles = windows[..<index].filter { $0.pid != getpid() }
                mask.controlOccluders = obstacles.map { cocoaFrame($0.frame, primaryHeight: primaryHeight) }
                if mask.editing {
                    mask.visibleRects = nil
                    if !mask.panel.isVisible { mask.panel.orderFrontRegardless() }
                    continue
                }
                var area = maskArea(mask, in: target.frame)
                if mask.coversPiPOutline {
                    let center = CGPoint(x: area.midX, y: area.midY)
                    let screen = NSScreen.screens.first {
                        quartzFrame($0.frame, primaryHeight: primaryHeight).contains(center)
                    }
                    let padded = mask.piPCoverFrame(area)
                    area = screen.map {
                        padded.intersection(quartzFrame($0.frame, primaryHeight: primaryHeight)).union(area)
                    } ?? padded
                    mask.tint.pipContent = CGRect(x: target.frame.minX - area.minX, y: area.maxY - target.frame.maxY,
                                                 width: target.frame.width, height: target.frame.height)
                } else {
                    mask.tint.pipContent = nil
                }
                var exposed = [CGRect(origin: .zero, size: area.size)]
                for obstacle in obstacles {
                    let overlap = area.intersection(obstacle.frame)
                    if overlap.isNull { continue }
                    let local = CGRect(x: overlap.minX - area.minX,
                                       y: area.maxY - overlap.maxY,
                                       width: overlap.width, height: overlap.height)
                    exposed = exposed.flatMap { subtract($0, by: local) }
                    if exposed.isEmpty { break }
                }
                if exposed.isEmpty { mask.panel.orderOut(nil); continue }
                let frame = cocoaFrame(area, primaryHeight: primaryHeight)
                if mask.panel.frame != frame { mask.panel.setFrame(frame, display: true) }
                mask.visibleRects = exposed
                if !mask.panel.isVisible { mask.panel.orderFrontRegardless() }
            }
        }
        refreshControls()
    }

    private func refreshControls() {
        let active = Set(masks.map(ObjectIdentifier.init))
        for id in handles.keys.filter({ !active.contains($0) }) {
            handles[id]?.hide()
            handles.removeValue(forKey: id)
        }
        for mask in masks {
            mask.syncEditToolbar()
            let id = ObjectIdentifier(mask)
            let handle = handles[id] ?? MaskHandle(owner: self, mask: mask)
            handles[id] = handle
            guard !hidden, mask.enabled, mask.panel.isVisible, !mask.editing else { handle.hide(); continue }
            if bar.mask === mask && bar.panel.isVisible {
                handle.hide()
                bar.show(mask, frame: mask.controlFrame)
            } else if mask.fullyCoversPiP && !mask.controlFrame.insetBy(dx: -44, dy: -44).contains(NSEvent.mouseLocation) {
                handle.hide()
            } else {
                handle.place(near: mask.controlFrame)
            }
        }
        if let mask = bar.mask, hidden || !mask.enabled || !mask.panel.isVisible { bar.hide() }
    }

    func toggleBar(for mask: Mask) {
        if bar.mask === mask && bar.panel.isVisible { bar.hide() }
        else { bar.show(mask, frame: mask.controlFrame) }
        refreshControls()
    }

    func closeBar() { bar.hide(); refreshControls() }

    private func refreshPointer() {
        let pointer = NSEvent.mouseLocation
        for mask in masks where mask.spotlight && mask.panel.isVisible {
            let local = mask.tint.convert(mask.panel.convertPoint(fromScreen: pointer), from: nil)
            if abs(local.x - mask.tint.pointer.x) + abs(local.y - mask.tint.pointer.y) > 1 {
                mask.tint.pointer = local
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.minimumWidth = 245
        menu.addItem(.sectionHeader(title: "가리개 추가"))
        if !masks.contains(where: { if case .mirror = $0.target { true } else { false } }) {
            menu.addItem(item("아이폰 미러링 가리개 추가", #selector(selectMirror), symbol: "iphone"))
        }
        if pipMask == nil && UserDefaults.standard.bool(forKey: pipDisabledKey) {
            menu.addItem(item("Chrome PiP 자동 가리기 켜기", #selector(enablePiP), symbol: "pip"))
        }
        menu.addItem(item("현재 창 전체 가리기", #selector(addCurrentWindow), symbol: "macwindow"))
        menu.addItem(item("현재 창 일부만 가리기…", #selector(addCurrentWindowRegion), symbol: "rectangle.dashed"))
        let pick = item("창 선택해서 붙이기", nil, symbol: "macwindow.on.rectangle")
        pick.submenu = windowMenu()
        menu.addItem(pick)
        menu.addItem(item("떠 있는 가리개 추가", #selector(addFloating), symbol: "rectangle.on.rectangle"))

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "가리개 관리"))
        for (index, mask) in masks.enumerated() {
            let symbol: String
            switch mask.target {
            case .mirror: symbol = "iphone"
            case .chromePiP: symbol = "pip"
            case .window: symbol = "macwindow"
            case .floating: symbol = "rectangle.on.rectangle"
            }
            let row = maskOption(mask.name, #selector(selectMask), index, symbol: symbol)
            let state = hidden || !mask.enabled ? "숨김" : mask.panel.isVisible ? "표시 중" : "창 대기 중"
            setDetail(state, on: row)
            row.submenu = maskMenu(for: mask, at: index)
            menu.addItem(row)
        }
        let visibility = item(hidden ? "가리개 모두 표시" : "가리개 모두 숨기기", #selector(toggleAll),
                              symbol: hidden ? "eye" : "eye.slash")
        visibility.keyEquivalent = "d"
        visibility.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(visibility)

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "시선 감지"))
        let gaze = item("시선 알리미", #selector(toggleGazeCounter), symbol: "person.fill.viewfinder")
        gaze.state = gazeCounter == nil ? .off : .on
        let mode = GazeAlertPresentation.selected()
        let watching = cameraGuard.isEnabled && cameraGuard.hasOwner && hasRecentFrame
        let gazeDetail = watching ? "감지 중 · \(automaticCover.detectedCount)명" : gazeStatus
        setDetail(gazeCounter == nil ? "켜면 카메라 감지 시작" : gazeDetail, on: gaze)
        menu.addItem(gaze)
        let settings = item("시선 알리미 설정…", #selector(openGazeSettings), symbol: "slider.horizontal.3")
        let motion = GazeBlinkCadence.steady(in: .standard) || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? "계속 켜짐" : "거리별 깜빡임"
        setDetail(mode == .badge && !GazeDirection.enabled(in: .standard) ? "알리미만 · 방향 표시 꺼짐" :
                    "\(mode.title) · \(motion)", on: settings)
        menu.addItem(settings)
        menu.addItem(.separator())
        let preview = item("카메라 미리보기…", #selector(openCameraPreview), symbol: "camera.viewfinder")
        preview.state = cameraPreview == nil ? .off : .on
        menu.addItem(preview)
        let camera = item("카메라 트래킹", nil, symbol: cameraGuard.isEnabled ? "video.fill" : "video")
        setDetail(cameraSummary, on: camera)
        camera.submenu = cameraMenu()
        menu.addItem(camera)
        menu.addItem(.separator())
        menu.addItem(item("창 가리개 종료", #selector(quit), symbol: "power"))
    }

    private func windowMenu() -> NSMenu {
        let choices = NSMenu()
        let windows = visibleWindows().filter {
            $0.pid != getpid() && NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier != mirrorBundleID
        }
        var unnamedCounts: [pid_t: Int] = [:]
        let unnamedTotals = Dictionary(grouping: windows.filter { $0.title.isEmpty || $0.title == $0.name }, by: \.pid)
        for window in windows {
            let unnamed = window.title.isEmpty || window.title == window.name
            let title: String
            if unnamed, (unnamedTotals[window.pid]?.count ?? 0) > 1 {
                unnamedCounts[window.pid, default: 0] += 1
                title = "\(window.name) · 창 \(unnamedCounts[window.pid] ?? 1)"
            } else {
                title = unnamed ? window.name : window.title
            }
            let choice = item(String(title.prefix(55)), #selector(addChosenWindow),
                              symbol: window.isFloating ? "pip" : "macwindow")
            if window.isFloating {
                if window.isChromePiP { choice.title = "Chrome PiP" }
                setDetail("\(window.name) · 항상 위 · \(Int(window.frame.width)) × \(Int(window.frame.height))", on: choice)
            } else if !unnamed {
                if #available(macOS 14.4, *) { setDetail(window.name, on: choice) }
                else { choice.title = String(window.displayName.prefix(60)) }
            }
            choice.tag = window.id
            choices.addItem(choice)
        }
        if choices.items.isEmpty { choices.addItem(disabledLabel("선택할 수 있는 창이 없습니다")) }
        return choices
    }

    private func cameraMenu() -> NSMenu {
        let menu = NSMenu()
        menu.minimumWidth = 248
        menu.addItem(disabledLabel(cameraSummary))
        if armedCount > 0 {
            let pause = item(maskTrackingPaused ? "가리개 반응 재개" : "가리개 반응 일시 정지",
                             #selector(toggleMaskPause), symbol: maskTrackingPaused ? "play" : "pause")
            setDetail("가리개 \(armedCount)개에 적용 · 시선 알리미는 그대로", on: pause)
            menu.addItem(pause)
        } else {
            menu.addItem(disabledLabel("가리개에서 ‘카메라 반응’을 켜세요"))
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "본인 얼굴"))
        let enroll = item(cameraGuard.hasOwner ? "나로 다시 지정…" : "나로 지정…", #selector(enrollOwner), symbol: "person.crop.circle")
        menu.addItem(enroll)
        menu.addItem(sliderItem("본인 인식 기준", Double(ownerTolerance()), ownerToleranceRange, 0,
                                #selector(changeOwnerTolerance(_:)), ends: ("엄격하게", "완만하게"),
                                valueText: { String(format: "%.2f", $0) }))
        if cameraGuard.hasOwner || cameraGuard.hasLegacyOwner {
            menu.addItem(item("본인 등록 정보 삭제…", #selector(resetOwner), symbol: "trash"))
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "시선 감지 · 알리미와 가리개 공통"))
        let activeSensitivity = StartSensitivity.current
        let sensitivity = item("시작 민감도", nil)
        setDetail(activeSensitivity.title, on: sensitivity)
        let sensitivityChoices = NSMenu()
        for option in StartSensitivity.allCases {
            let choice = item(option.title, #selector(changeStartSensitivity(_:)))
            choice.tag = option.rawValue
            choice.state = option == activeSensitivity ? .on : .off
            setDetail(option.detail, on: choice)
            sensitivityChoices.addItem(choice)
        }
        sensitivity.submenu = sensitivityChoices
        menu.addItem(sensitivity)
        menu.addItem(sliderItem("반응 거리", Double(approachMeters()), approachRange, 0,
                                #selector(changeBodyProximity(_:)), ends: ("0.5m", "30m"),
                                valueText: { String(format: "약 %.1fm", $0) }))
        menu.addItem(sliderItem("좌우 가림 유지 각도", coverHoldAngle(), coverHoldAngleRange, 0,
                                #selector(changeCoverHoldAngle(_:)), ends: ("10°", "55°"),
                                valueText: { String(format: "%.0f°", $0) }))
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "가리개 동작"))
        menu.addItem(sliderItem("자동 가림 해제 대기", coverReleaseDelay(), coverReleaseDelayRange, 0,
                                #selector(changeCoverReleaseDelay(_:)), ends: ("0초", "10초"),
                                valueText: { $0 < 0.05 ? "즉시" : String(format: "%.1f초", $0) }))
        let gesture = item("손 신호로 가리기·풀기", #selector(toggleHandGesture))
        setDetail("주먹 1초로 가리기 · 손바닥 1초로 풀기", on: gesture)
        gesture.state = UserDefaults.standard.bool(forKey: "handGestureOff") ? .off : .on
        menu.addItem(gesture)
        let indicator = item("가림 이유 아이콘 표시", #selector(toggleCameraIndicator))
        indicator.state = UserDefaults.standard.bool(forKey: "cameraIndicatorOff") ? .off : .on
        menu.addItem(indicator)
        return menu
    }

    private func maskMenu(for mask: Mask, at index: Int) -> NSMenu {
        let menu = NSMenu()
        menu.minimumWidth = 248
        let isMirror: Bool
        let isFloating: Bool
        switch mask.target {
        case .mirror:
            isMirror = true
            isFloating = false
        case .floating:
            isMirror = false
            isFloating = true
        case .window, .chromePiP:
            isMirror = false
            isFloating = false
        }
        if hidden {
            menu.addItem(item("가리개 모두 다시 표시", #selector(toggleAll), symbol: "eye"))
        }
        menu.addItem(maskOption(mask === pipMask ? "PiP 자동 가리기" : "가리개 표시",
                                #selector(toggleMask), index, checked: mask.enabled))
        let background = item("배경색", nil)
        background.image = colorSwatch(mask.color)
        if #available(macOS 27, *) { background.preferredImageVisibility = .visible }
        background.submenu = backgroundMenu(for: mask, at: index)
        menu.addItem(background)
        menu.addItem(sliderItem("불투명도", Double(mask.opacity), 0.05...1, index, #selector(changeOpacity(_:)),
                                valueText: { "\(Int(($0 * 100).rounded()))%" }))
        let editTitle = mask.editing ? "이 위치로 고정" : isFloating ? "위치·크기 조절…" : "영역 직접 조절…"
        menu.addItem(maskOption(editTitle, #selector(toggleEditing(_:)), index,
                                symbol: mask.editing ? "checkmark" : "crop"))

        if !isFloating {
            let area = item("가리는 영역", nil, symbol: "rectangle.dashed")
            let areaMenu = NSMenu()
            areaMenu.addItem(maskOption(isMirror ? "조작부까지 가리기" : "창 전체", #selector(showEntireWindow(_:)),
                                        index, checked: mask.customRegion == nil && !mask.contentOnly))
            areaMenu.addItem(maskOption(isMirror ? "아이폰 화면만 가리기" : "내용만", #selector(showContentOnly(_:)),
                                        index, checked: mask.customRegion == nil && mask.contentOnly))
            if mask.target == .chromePiP && mask.customRegion == nil && !mask.contentOnly {
                let shadow = maskOption("그림자까지 넓게 덮기", #selector(togglePiPShadow(_:)), index, checked: mask.coversPiPShadow)
                setDetail("완전히 가릴 때만 좌우 24pt · 위 18pt · 아래 30pt 추가", on: shadow)
                areaMenu.addItem(shadow)
            }
            if mask.customRegion == nil && mask.contentOnly {
                areaMenu.addItem(sliderItem("상단 제외 높이", Double(mask.topInset), 20...120, index,
                                            #selector(changeTopInset(_:)), valueText: { "\(Int($0.rounded()))pt" }))
            }
            if mask.customRegion != nil { setDetail("직접 지정한 영역", on: area) }
            area.submenu = areaMenu
            menu.addItem(area)
            menu.addItem(maskOption("같은 창에 새 영역 추가", #selector(addRegionSameWindow(_:)), index, symbol: "plus"))
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "가리개 동작"))
        let tracking = maskOption("카메라 반응", #selector(toggleMaskTracking(_:)), index, checked: mask.cameraTrackingEnabled)
        setDetail(maskTrackingPaused ? "일시 정지 중 · 카메라 트래킹에서 재개" :
                    "켜면 카메라로 시선을 감지해 가립니다", on: tracking)
        menu.addItem(tracking)
        menu.addItem(maskOption("뒤 창으로 클릭 통과", #selector(toggleClickThrough(_:)), index, checked: mask.clickThrough))
        let appearance = item("모양 설정", nil, symbol: "paintbrush")
        appearance.submenu = appearanceMenu(for: mask, at: index)
        menu.addItem(appearance)

        if !isMirror {
            menu.addItem(.separator())
            menu.addItem(maskOption("가리개 삭제", #selector(removeMask), index, symbol: "trash"))
        }
        return menu
    }

    private func colorSwatch(_ shade: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 15, height: 15), flipped: false) { rect in
            let swatch = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3)
            shade.setFill()
            swatch.fill()
            NSColor.separatorColor.setStroke()
            swatch.stroke()
            return true
        }
    }

    private func backgroundMenu(for mask: Mask, at index: Int) -> NSMenu {
        let colors = NSMenu()
        colors.addItem(maskOption("화면에서 색 찍기…", #selector(sampleColor(_:)), index, symbol: "eyedropper"))
        colors.addItem(maskOption("색상 선택기…", #selector(chooseColor(_:)), index, symbol: "paintpalette"))
        colors.addItem(.separator())
        for (title, shade) in [
            ("검정", NSColor.black),
            ("짙은 회색", NSColor(calibratedWhite: 0.18, alpha: 1)),
            ("남색", NSColor(calibratedRed: 0.04, green: 0.10, blue: 0.27, alpha: 1)),
            ("갈색", NSColor(calibratedRed: 0.26, green: 0.14, blue: 0.08, alpha: 1)),
            ("흰색", NSColor.white)
        ] {
            let matches = mask.color.usingColorSpace(.sRGB) == shade.usingColorSpace(.sRGB)
            let preset = maskOption(title, #selector(setPresetColor(_:)), index, checked: matches)
            preset.representedObject = shade
            preset.image = colorSwatch(shade)
            if #available(macOS 27, *) { preset.preferredImageVisibility = .visible }
            colors.addItem(preset)
        }
        return colors
    }

    private func appearanceMenu(for mask: Mask, at index: Int) -> NSMenu {
        let menu = NSMenu()
        menu.minimumWidth = 248
        menu.addItem(maskOption("테두리 표시", #selector(toggleBorder(_:)), index, checked: mask.border))
        menu.addItem(sliderItem("모서리 둥글기", Double(mask.cornerRadius), 0...28, index,
                                #selector(changeCornerRadius(_:)), valueText: { $0.rounded() == 0 ? "각지게" : "\(Int($0.rounded()))pt" }))
        menu.addItem(.separator())
        menu.addItem(maskOption("마우스 주변 밝게", #selector(toggleSpotlight(_:)), index, checked: mask.spotlight))
        if mask.spotlight {
            menu.addItem(sliderItem("밝게 보일 범위", Double(mask.spotlightRadius), 30...200, index,
                                    #selector(changeSpotlightRadius(_:)), valueText: { "\(Int($0.rounded()))pt" }))
        }
        return menu
    }

    private func item(_ title: String, _ action: Selector?, symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        if action != nil { item.target = self }
        if let symbol {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
        }
        return item
    }

    private func maskOption(_ title: String, _ action: Selector, _ index: Int,
                            checked: Bool? = nil, symbol: String? = nil) -> NSMenuItem {
        let option = item(title, action, symbol: symbol)
        option.tag = index
        if let checked { option.state = checked ? .on : .off }
        return option
    }

    private func setDetail(_ detail: String, on item: NSMenuItem) {
        if #available(macOS 14.4, *) { item.subtitle = detail }
        item.toolTip = detail
    }

    private func disabledLabel(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func sliderItem(_ title: String, _ value: Double, _ range: ClosedRange<Double>,
                            _ index: Int, _ action: Selector, ends: (String, String)? = nil,
                            valueText: @escaping (Double) -> String) -> NSMenuItem {
        let extraHeight: CGFloat = ends == nil ? 0 : 15
        let slider = MenuSlider(value: value, minValue: range.lowerBound, maxValue: range.upperBound, target: self, action: action)
        slider.tag = index
        slider.controlSize = .small
        slider.setAccessibilityLabel(title)
        slider.frame = NSRect(x: 15, y: 6 + extraHeight, width: 218, height: 22)
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.frame = NSRect(x: 16, y: 31 + extraHeight, width: 145, height: 17)
        titleLabel.font = .menuFont(ofSize: 12)
        let valueLabel = NSTextField(labelWithString: "")
        valueLabel.frame = NSRect(x: 163, y: 31 + extraHeight, width: 70, height: 17)
        valueLabel.alignment = .right
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        slider.onValueChange = { [weak slider] value in
            let text = valueText(value)
            valueLabel.stringValue = text
            slider?.setAccessibilityValueDescription(text)
        }
        slider.onValueChange?(value)
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 248, height: 53 + extraHeight))
        holder.addSubview(slider)
        holder.addSubview(titleLabel)
        holder.addSubview(valueLabel)
        if let ends {
            for (index, label) in [ends.0, ends.1].enumerated() {
                let caption = NSTextField(labelWithString: label)
                caption.frame = NSRect(x: index == 0 ? 16 : 153, y: 7, width: 80, height: 14)
                caption.alignment = index == 0 ? .left : .right
                caption.font = .menuFont(ofSize: 10)
                caption.textColor = .secondaryLabelColor
                holder.addSubview(caption)
            }
        }
        let item = NSMenuItem()
        item.view = holder
        return item
    }

    @objc private func selectMirror() {
        let mirror: Mask
        if let existing = masks.first(where: { if case .mirror = $0.target { true } else { false } }) {
            mirror = existing
        } else {
            mirror = Mask(target: .mirror, name: "아이폰 미러링")
            mirror.owner = self
            mirror.contentOnly = true
            mirror.opacity = CGFloat(UserDefaults.standard.double(forKey: "mirrorOpacity"))
            if mirror.opacity == 0 { mirror.opacity = 0.35 }
            masks.insert(mirror, at: 0)
        }
        selected = mirror
        mirror.enabled = true
        hidden = false
        refresh()
    }
    @objc private func selectMask(_ sender: NSMenuItem) { selected = masks[sender.tag] }
    @objc private func toggleMask(_ sender: NSMenuItem) {
        let mask = masks[sender.tag]
        mask.enabled.toggle()
        if mask === pipMask { UserDefaults.standard.set(!mask.enabled, forKey: pipDisabledKey) }
        if !mask.enabled && bar.mask === mask { bar.hide() }
        refresh()
    }

    private func maskArea(_ mask: Mask, in target: CGRect) -> CGRect {
        let top = mask.contentOnly ? min(mask.topInset, target.height - 1) : 0
        return mask.customRegion.map { regionFrame($0, in: target) }
            ?? CGRect(x: target.minX, y: target.minY + top, width: target.width, height: target.height - top)
    }

    private func beginEditing(_ mask: Mask) {
        mask.enabled = true
        hidden = false
        refresh()
        if let anchor = mask.anchorFrame {
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
            let area = maskArea(mask, in: quartzFrame(anchor, primaryHeight: primaryHeight))
            mask.panel.setFrame(cocoaFrame(area, primaryHeight: primaryHeight), display: true)
        }
        mask.setEditing(true)
        if bar.mask === mask { bar.hide() }
        refreshControls()
        NSApp.activate(ignoringOtherApps: true)
        mask.panel.makeKey()
    }

    @discardableResult
    private func attachCurrentWindow() -> Mask? {
        let candidates = visibleWindows().filter {
            $0.pid != getpid() && NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier != mirrorBundleID
        }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let window = candidates.first { $0.pid == frontPID && !$0.isFloating }
            ?? candidates.first { $0.pid == frontPID } ?? candidates.first { !$0.isFloating } ?? candidates.first
        guard let window else { NSSound.beep(); return nil }
        return attach(window)
    }

    @objc private func enablePiP() { _ = activatePiP() }

    private func activatePiP() -> Mask {
        UserDefaults.standard.removeObject(forKey: pipDisabledKey)
        let mask = pipMask ?? addPiPMask()
        mask.enabled = true
        hidden = false
        selected = mask
        refresh()
        return mask
    }

    @discardableResult
    private func attach(_ window: ScreenWindow) -> Mask {
        if window.isChromePiP {
            pipWindowID = window.id
            return activatePiP()
        }
        let mask = Mask(target: .window(window.id), name: window.displayName)
        mask.owner = self
        masks.append(mask)
        selected = mask
        refresh()
        return mask
    }

    @objc private func addCurrentWindow() { attachCurrentWindow() }

    @objc private func addCurrentWindowRegion() {
        guard let mask = attachCurrentWindow() else { return }
        mask.customRegion = CGRect(x: 0.15, y: 0.2, width: 0.7, height: 0.5)
        beginEditing(mask)
    }

    @objc private func addChosenWindow(_ sender: NSMenuItem) {
        guard let window = visibleWindows().first(where: { $0.id == sender.tag }) else { NSSound.beep(); return }
        attach(window)
    }

    @objc private func addFloating() {
        let mask = Mask(target: .floating, name: "떠 있는 가리개 \(masks.count)")
        mask.owner = self
        masks.append(mask)
        selected = mask
        beginEditing(mask)
    }

    @objc private func addRegionSameWindow(_ sender: NSMenuItem) {
        let source = masks[sender.tag]
        if case .floating = source.target { return }
        let baseName = source.name.components(separatedBy: " · 영역").first ?? source.name
        let count = masks.filter { $0.name.hasPrefix(baseName + " · 영역") }.count + 1
        let mask = Mask(target: source.target, name: "\(baseName) · 영역 \(count)")
        mask.owner = self
        mask.customRegion = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.35)
        mask.opacity = source.opacity
        mask.color = source.color
        masks.append(mask)
        selected = mask
        beginEditing(mask)
    }

    @objc private func toggleEditing(_ sender: NSMenuItem) {
        let mask = masks[sender.tag]
        if mask.editing {
            finishEditing(mask)
        } else {
            beginEditing(mask)
        }
    }

    @objc private func removeMask(_ sender: NSMenuItem) {
        guard masks.indices.contains(sender.tag) else { return }
        deleteMask(masks[sender.tag])
    }

    func deleteMask(_ mask: Mask) {
        guard let index = masks.firstIndex(where: { $0 === mask }) else { return }
        if mask === pipMask {
            pipMask = nil
            UserDefaults.standard.set(true, forKey: pipDisabledKey)
        }
        masks.remove(at: index)
        if mask.cameraTrackingEnabled { syncCameraUse() }
        mask.setEditing(false)
        mask.panel.orderOut(nil)
        if bar.mask === mask { bar.hide() }
        if colorTarget === mask {
            colorTarget = nil
            if maskColorWell.isActive { maskColorWell.deactivate(); NSColorPanel.shared.orderOut(nil) }
        }
        if selected === mask { selected = masks.first }
        refresh()
    }

    func finishEditing(_ mask: Mask) {
        guard mask.editing else { return }
        mask.setEditing(false)
        switch mask.target {
        case .floating: break
        case .mirror, .chromePiP, .window:
            if let anchor = mask.anchorFrame {
                let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
                let target = quartzFrame(anchor, primaryHeight: primaryHeight)
                let area = quartzFrame(mask.panel.frame, primaryHeight: primaryHeight)
                if let region = normalizedRegion(for: area, in: target) { mask.customRegion = region }
            }
        }
        refresh()
    }

    @objc private func changeOpacity(_ slider: NSSlider) { setOpacity(masks[slider.tag], value: slider.doubleValue) }

    func setOpacity(_ mask: Mask, value: Double) {
        mask.opacity = CGFloat(value)
        if case .mirror = mask.target { UserDefaults.standard.set(value, forKey: "mirrorOpacity") }
        if mask === pipMask { UserDefaults.standard.set(value, forKey: "chromePiPOpacity") }
    }

    func hideMask(_ mask: Mask) {
        mask.enabled = false
        bar.hide()
        refresh()
    }

    func showSettings(for mask: Mask, at view: NSView) {
        guard let index = masks.firstIndex(where: { $0 === mask }) else { return }
        maskMenu(for: mask, at: index).popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.maxY), in: view)
    }

    @objc private func changeCornerRadius(_ slider: NSSlider) {
        masks[slider.tag].cornerRadius = CGFloat(slider.doubleValue.rounded())
    }
    @objc private func changeSpotlightRadius(_ slider: NSSlider) {
        masks[slider.tag].spotlightRadius = CGFloat(slider.doubleValue)
    }
    private func applyCameraBoost() {
        let boost: CGFloat = automaticCover.isActive || cameraGuard.manualBlack ? 1 : 0
        let indicators = cameraCoverSymbols(manual: cameraGuard.manualBlack, automatic: automaticCover)
        let showIndicators = !UserDefaults.standard.bool(forKey: "cameraIndicatorOff")
        for mask in masks {
            let activeBoost = !maskTrackingPaused && mask.cameraTrackingEnabled && cameraGuard.isEnabled ? boost : 0
            mask.privacyBoost = activeBoost
            mask.tint.cameraIndicators = showIndicators && activeBoost > 0 ? indicators : []
        }
    }
    @objc private func toggleCameraIndicator() {
        let off = UserDefaults.standard.bool(forKey: "cameraIndicatorOff")
        UserDefaults.standard.set(!off, forKey: "cameraIndicatorOff")
        applyCameraBoost()
    }
    @objc private func toggleHandGesture() {
        let off = UserDefaults.standard.bool(forKey: "handGestureOff")
        UserDefaults.standard.set(!off, forKey: "handGestureOff")
        syncCameraUse()
    }
    private func syncCameraUse() {
        if armedCount == 0 { maskTrackingPaused = false }
        cameraGuard.setGestureMonitoring(coverTrackingRequested && !UserDefaults.standard.bool(forKey: "handGestureOff"))
        if cameraRequested {
            cameraGuard.start()
        } else {
            cameraGuard.stop()
        }
        applyCameraBoost()
    }

    private var hasRecentFrame: Bool {
        lastCameraUpdate.map { CACurrentMediaTime() - $0 < 2 } ?? false
    }

    private var gazeStatus: String {
        cameraGuard.isEnabled && cameraGuard.hasOwner && !hasRecentFrame
            ? "카메라 영상을 기다리는 중" : cameraGuard.status
    }

    private func updateGazeCounter() {
        let ready = cameraGuard.isEnabled && cameraGuard.hasOwner && hasRecentFrame
        let cover = gazeCounter != nil && ready ? automaticCover : nil
        let distances = cover?.directionDistances ?? [:]
        if let gazeCounter {
            let showBadge = GazeAlertPresentation.selected().showsBadge
            if !showBadge && gazeCounter.isVisible { gazeCounter.orderOut(nil) }
            gazeCounter.update(count: cover?.detectedCount, status: gazeStatus, effect: GazeAlertEffect.current,
                               nearestDistance: cover?.nearestDistance, sectorDistances: cover?.sectorDistances ?? [:])
            if showBadge && !gazeCounter.isVisible { gazeCounter.orderFrontRegardless() }
        }
        if let gazeSettings, gazeSettings.isVisible {
            gazeSettings.updateStatus(active: gazeCounter != nil,
                                      detail: cover.map { "감지 중 · \($0.detectedCount)명" } ?? gazeStatus,
                                      warning: !distances.isEmpty)
        }
        gazeMonitorBorders.update(distances: distances, preview: gazeSettings?.screenExample)
    }

    @objc private func openGazeSettings() {
        NSApp.activate(ignoringOtherApps: true)
        if gazeSettings == nil {
            let panel = GazeSettingsPanel()
            panel.onChange = { [weak self] in self?.updateGazeCounter() }
            panel.onToggle = { [weak self] in self?.toggleGazeCounter() }
            gazeSettings = panel
        }
        gazeSettings?.present()
        updateGazeCounter()
    }

    @objc private func toggleGazeCounter() {
        if let gazeCounter {
            gazeCounter.orderOut(nil)
            self.gazeCounter = nil
        } else {
            gazeCounter = GazeCounterPanel()
        }
        syncCameraUse()
        updateGazeCounter()
    }

    @objc private func openCameraPreview() {
        if let panel = cameraPreview {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let panel = CameraPreviewPanel(camera: cameraGuard)
        panel.activeMaskCount = { [weak self] in
            self?.masks.count { $0.privacyBoost > 0 && $0.panel.isVisible } ?? 0
        }
        panel.onClose = { [weak self] in
            guard let self else { return }
            self.cameraPreview = nil
            self.syncCameraUse()
        }
        cameraPreview = panel
        panel.present()
        syncCameraUse()
    }
    @objc private func toggleMaskPause() {
        maskTrackingPaused.toggle()
        syncCameraUse()
    }
    @objc private func changeOwnerTolerance(_ slider: NSSlider) {
        UserDefaults.standard.set(slider.doubleValue, forKey: ownerToleranceKey)
    }
    @objc private func changeStartSensitivity(_ sender: NSMenuItem) {
        guard let option = StartSensitivity(rawValue: sender.tag) else { return }
        UserDefaults.standard.set(option.rawValue, forKey: StartSensitivity.preference)
    }
    @objc private func changeBodyProximity(_ slider: NSSlider) {
        UserDefaults.standard.set((slider.doubleValue * 10).rounded() / 10, forKey: "approachMeters")
    }
    @objc private func changeCoverHoldAngle(_ slider: NSSlider) {
        UserDefaults.standard.set(slider.doubleValue.rounded(), forKey: coverHoldAngleKey)
    }
    @objc private func changeCoverReleaseDelay(_ slider: NSSlider) {
        UserDefaults.standard.set((slider.doubleValue * 10).rounded() / 10, forKey: coverReleaseDelayKey)
    }
    @objc private func enrollOwner() {
        let alert = NSAlert()
        alert.messageText = "본인 얼굴 지정"
        alert.informativeText = "카메라 앞에 혼자 앉아 화면 쪽을 바라봐 주세요. 사진은 저장하지 않고 얼굴 특징만 키체인에 보관합니다."
        alert.addButton(withTitle: "시작")
        alert.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            cameraGuard.enroll()
        }
    }
    @objc private func resetOwner() {
        let alert = NSAlert()
        alert.messageText = "본인 얼굴 등록 정보를 삭제할까요?"
        alert.informativeText = "삭제 후에는 다시 지정해야 카메라 트래킹을 사용할 수 있습니다."
        alert.addButton(withTitle: "삭제")
        alert.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            if !cameraGuard.resetOwner() { NSSound.beep(); syncCameraUse(); return }
            maskTrackingPaused = armedCount > 0
            automaticCover = .init()
            syncCameraUse()
        }
    }
    @objc private func toggleMaskTracking(_ sender: NSMenuItem) {
        let mask = masks[sender.tag]
        mask.cameraTrackingEnabled.toggle()
        syncCameraUse()
    }
    @objc private func changeTopInset(_ slider: NSSlider) {
        masks[slider.tag].topInset = CGFloat(slider.doubleValue)
        refresh()
    }
    @objc private func showEntireWindow(_ sender: NSMenuItem) {
        let mask = masks[sender.tag]
        if mask.editing { mask.setEditing(false) }
        mask.customRegion = nil
        mask.contentOnly = false
        refresh()
    }
    @objc private func showContentOnly(_ sender: NSMenuItem) {
        let mask = masks[sender.tag]
        if mask.editing { mask.setEditing(false) }
        mask.customRegion = nil
        mask.contentOnly = true
        refresh()
    }
    @objc private func toggleSpotlight(_ sender: NSMenuItem) { toggleSpotlightFor(masks[sender.tag]) }
    func toggleSpotlightFor(_ mask: Mask) { mask.spotlight.toggle() }
    @objc private func togglePiPShadow(_ sender: NSMenuItem) {
        let mask = masks[sender.tag]
        mask.coversPiPShadow.toggle()
        if mask === pipMask { UserDefaults.standard.set(mask.coversPiPShadow, forKey: pipShadowKey) }
        refresh()
    }
    @objc private func toggleBorder(_ sender: NSMenuItem) { masks[sender.tag].border.toggle() }
    @objc private func chooseColor(_ sender: NSMenuItem) { chooseBackground(for: masks[sender.tag]) }
    @objc private func sampleColor(_ sender: NSMenuItem) { sampleBackground(for: masks[sender.tag]) }

    func chooseBackground(for mask: Mask) {
        colorTarget = mask
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        maskColorWell.target = self
        maskColorWell.action = #selector(changeColor(_:))
        maskColorWell.isContinuous = true
        maskColorWell.color = mask.color
        NSApp.activate(ignoringOtherApps: true)
        maskColorWell.activate(true)
        panel.level = .popUpMenu
        panel.makeKeyAndOrderFront(nil)
    }

    func sampleBackground(for mask: Mask) {
        if maskColorWell.isActive { maskColorWell.deactivate(); NSColorPanel.shared.orderOut(nil) }
        sampler.show { [weak self, weak mask] color in
            guard let self, let mask, let color else { return }
            self.applyBackground(color, to: mask)
        }
    }

    private func applyBackground(_ color: NSColor, to mask: Mask) {
        guard let rgb = color.usingColorSpace(.sRGB) else { return }
        mask.color = color.withAlphaComponent(1)
        if bar.mask === mask { bar.colorButton.contentTintColor = mask.color }
        if maskColorWell.isActive && colorTarget === mask && maskColorWell.color != mask.color {
            maskColorWell.color = mask.color
        }
        if let key = mask.savedColorKey, !CommandLine.arguments.contains("--self-test"),
           mask === pipMask || (mask.target == .mirror && masks.first { $0.target == .mirror } === mask) {
            UserDefaults.standard.set([rgb.redComponent, rgb.greenComponent, rgb.blueComponent], forKey: key)
        }
    }

    @objc private func setPresetColor(_ sender: NSMenuItem) {
        guard let color = sender.representedObject as? NSColor else { return }
        applyBackground(color, to: masks[sender.tag])
    }

    @objc private func changeColor(_ sender: NSColorWell) {
        if let mask = colorTarget { applyBackground(sender.color, to: mask) }
    }

    @objc private func toggleClickThrough(_ sender: NSMenuItem) { masks[sender.tag].clickThrough.toggle() }
    @objc private func toggleAll() { hidden.toggle(); refresh() }
    @objc private func quit() { NSApplication.shared.terminate(nil) }
}

if let flag = CommandLine.arguments.firstIndex(of: "--detect-image"), flag + 1 < CommandLine.arguments.count {
    guard let image = CIImage(contentsOf: URL(fileURLWithPath: CommandLine.arguments[flag + 1])) else { print("이미지 열기 실패"); exit(1) }
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, Int(image.extent.width), Int(image.extent.height), kCVPixelFormatType_32BGRA, nil, &buffer)
    guard let buffer else { exit(1) }
    CIContext().render(image, to: buffer)
    for tiled in [false, true] {
        let start = CFAbsoluteTimeGetCurrent()
        let found = detectFaces(buffer, tiled: tiled)
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        print(tiled ? "보강 감지" : "기존 감지", found.count, "명", ms, "ms",
              found.map {
                  let yaw = $0.yawForDecision.map { String(format: "%.1f°", $0 * 180 / .pi) } ?? "-"
                  let pitch = $0.pitchForDecision.map { String(format: "%.1f°", $0 * 180 / .pi) } ?? "-"
                  return String(format: "(%.2f,%.2f w%.3f yaw %@ pitch %@)",
                                $0.boundingBox.midX, $0.boundingBox.midY, $0.boundingBox.width, yaw, pitch)
              })
    }
    exit(0)
}

private extension ShadeApp {
    func checkWindowOcclusion() {
        let height = NSScreen.screens.first?.frame.height ?? 0
        let owner = getpid() + 1
        func window(_ id: Int, _ pid: pid_t, _ frame: CGRect, layer: Int = 0) -> ScreenWindow {
            ScreenWindow([
                kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
                kCGWindowLayer as String: layer, kCGWindowBounds as String: frame.dictionaryRepresentation
            ])!
        }
        let mask = Mask(target: .window(1), name: "창 겹침 검사")
        masks.append(mask)
        defer {
            timer?.invalidate()
            mask.panel.orderOut(nil)
            handles[ObjectIdentifier(mask)]?.hide()
        }
        func check(_ stack: [ScreenWindow], _ frame: CGRect, _ visible: CGRect?) {
            refreshMasks(windows: stack)
            precondition(mask.panel.isVisible == (visible != nil))
            if let visible {
                precondition(mask.panel.frame == cocoaFrame(frame, primaryHeight: height))
                precondition(mask.visibleRects == [visible])
            }
        }

        let initial = CGRect(x: 120, y: 120, width: 320, height: 220)
        check([window(1, owner, initial)], initial, CGRect(origin: .zero, size: initial.size))
        let frame = CGRect(x: 160, y: 140, width: 400, height: 240)
        let target = window(1, owner, frame)
        let full = CGRect(origin: .zero, size: frame.size)
        let right = CGRect(x: 360, y: 140, width: 200, height: 240)
        let left = CGRect(x: 0, y: 0, width: 200, height: 240)
        let ownPanel = window(3, getpid(), frame)
        check([ownPanel, target], frame, full)
        precondition(mask.controlOccluders.isEmpty)
        check([window(2, owner, right, layer: NSWindow.Level.floating.rawValue), target], frame, left)
        for pid in [owner, owner + 1] {
            let front = window(2, pid, right)
            check([front, target], frame, left)
            precondition(mask.controlOccluders == [cocoaFrame(right, primaryHeight: height)])
            check([window(2, pid, frame), target], frame, nil)
            check([target, front], frame, full)
            precondition(mask.controlOccluders.isEmpty)
            mask.customRegion = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
            let region = CGRect(x: 260, y: 200, width: 200, height: 120)
            check([front, target], region, CGRect(x: 0, y: 0, width: 100, height: 120))
            check([target], region, CGRect(origin: .zero, size: region.size))
            mask.customRegion = nil
        }
    }
}

if CommandLine.arguments.contains("--self-test") {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    ShadeApp().checkWindowOcclusion()
    let frame = cocoaFrame(CGRect(x: 10, y: 20, width: 100, height: 200), primaryHeight: 900)
    precondition(frame == CGRect(x: 10, y: 680, width: 100, height: 200))
    let sample: [String: Any] = [
        kCGWindowNumber as String: NSNumber(value: 1),
        kCGWindowOwnerPID as String: NSNumber(value: 2),
        kCGWindowLayer as String: NSNumber(value: 0),
        kCGWindowBounds as String: ["X": "-1369", "Y": -1170, "Width": 1920, "Height": 1170]
    ]
    precondition(ScreenWindow(sample)?.frame.minX == -1369)
    var floating = sample
    floating[kCGWindowOwnerName as String] = "Google Chrome"
    floating[kCGWindowLayer as String] = NSWindow.Level.floating.rawValue
    floating[kCGWindowName as String] = "PIP 모드"
    floating[kCGWindowBounds as String] = ["X": -285, "Y": 378, "Width": 284, "Height": 160]
    let pip = ScreenWindow(floating)!
    let blend = Mask(target: .chromePiP, name: "테두리 검사")
    blend.opacity = 1
    blend.customRegion = normalizedRegion(for: pip.frame, in: pip.frame)
    let tightCover = pip.frame.insetBy(dx: -1, dy: -1)
    precondition(blend.customRegion == nil && blend.piPCoverFrame(pip.frame) == tightCover)
    blend.customRegion = CGRect(x: 0, y: 0, width: 0.5, height: 0.5)
    precondition(blend.piPCoverFrame(pip.frame) == pip.frame)
    blend.customRegion = nil
    blend.opacity = 0.5952085433467742
    precondition(blend.piPCoverFrame(pip.frame) == tightCover)
    blend.privacyBoost = 1
    precondition(blend.fullyCoversPiP && blend.piPCoverFrame(pip.frame) == tightCover)
    blend.coversPiPShadow = true
    precondition(blend.piPCoverFrame(pip.frame).width == pip.frame.width + 48)
    blend.contentOnly = true
    precondition(!blend.coversPiPOutline)
    precondition(pip.isChromePiP && pip.isFloating)
    floating[kCGWindowName as String] = "Downloads"
    precondition(ScreenWindow(floating)?.isChromePiP == false)
    floating[kCGWindowName as String] = "Picture in Picture"
    precondition(ScreenWindow(floating)?.isChromePiP == true)
    floating[kCGWindowLayer as String] = 0
    precondition(ScreenWindow(floating)?.isChromePiP == false)
    floating[kCGWindowLayer as String] = NSWindow.Level.popUpMenu.rawValue
    precondition(ScreenWindow(floating) == nil)
    floating[kCGWindowLayer as String] = -1
    precondition(ScreenWindow(floating) == nil)
    floating[kCGWindowLayer as String] = NSWindow.Level.floating.rawValue
    floating[kCGWindowAlpha as String] = 0
    precondition(ScreenWindow(floating) == nil)
    let targetFrame = CGRect(x: 100, y: 200, width: 400, height: 600)
    let selectedArea = CGRect(x: 200, y: 260, width: 160, height: 120)
    let region = normalizedRegion(for: selectedArea, in: targetFrame)!
    precondition(regionFrame(region, in: targetFrame) == selectedArea)
    precondition(regionFrame(region, in: CGRect(x: 500, y: 500, width: 800, height: 300))
                 == CGRect(x: 700, y: 530, width: 320, height: 60))
    precondition(normalizedRegion(for: CGRect(x: 2000, y: 2000, width: 20, height: 20), in: targetFrame) == nil)
    let editBase = CGRect(x: 100, y: 100, width: 300, height: 200)
    precondition(editedFrame(editBase, dx: 20, dy: -10, edges: []) == CGRect(x: 120, y: 90, width: 300, height: 200))
    precondition(editedFrame(editBase, dx: 50, dy: 0, edges: .right) == CGRect(x: 100, y: 100, width: 350, height: 200))
    precondition(editedFrame(editBase, dx: 50, dy: 0, edges: .left) == CGRect(x: 150, y: 100, width: 250, height: 200))
    precondition(editedFrame(editBase, dx: 500, dy: 0, edges: .left) == CGRect(x: 280, y: 100, width: 120, height: 200))
    precondition(editedFrame(editBase, dx: 0, dy: 30, edges: .top) == CGRect(x: 100, y: 100, width: 300, height: 230))
    precondition(editedFrame(editBase, dx: 0, dy: 500, edges: .bottom) == CGRect(x: 100, y: 240, width: 300, height: 60))
    precondition(SFace() != nil, "SFace model must load from the application bundle")
    let sameEmbedding = FaceEmbedding([1] + Array(repeating: 0, count: 127))!
    let differentEmbedding = FaceEmbedding([0, 1] + Array(repeating: 0, count: 126))!
    precondition(sameEmbedding.distance(to: sameEmbedding) == 0)
    precondition(sameEmbedding.distance(to: differentEmbedding) == 1)
    precondition(FaceEmbedding(Array(repeating: 0, count: 128)) == nil)
    precondition(OwnerMatch.score(0.54, tolerance: 0.55, overlapsOwner: false) == .face)
    precondition(OwnerMatch.score(0.60, tolerance: 0.55, overlapsOwner: true) == .position)
    precondition(OwnerMatch.score(0.60, tolerance: 0.55, overlapsOwner: false) == nil)
    precondition(OwnerMatch.score(0.67, tolerance: 0.55, overlapsOwner: true) == nil)
    precondition(cameraCoverSymbols(manual: false, automatic: .init()).isEmpty)
    precondition(cameraCoverSymbols(manual: true, automatic: .init()) == ["✊"])
    precondition(cameraCoverSymbols(manual: false, automatic: .init(isActive: true, detectedCount: 1)) == ["👤 1"])
    precondition(cameraCoverSymbols(manual: true, automatic: .init(isActive: true, detectedCount: 12)) == ["✊", "👤 12"])
    let foregroundFace = CGRect(x: 0.42, y: 0.51, width: 0.16, height: 0.27)
    let foregroundBody = CGRect(x: 0.30, y: 0.19, width: 0.40, height: 0.62)
    let backgroundBody = CGRect(x: 0.47, y: 0.35, width: 0.06, height: 0.14)
    let backgroundShoulders = Torso(left: CGPoint(x: 0.48, y: 0.44), right: CGPoint(x: 0.52, y: 0.44))
    let fallbackShoulders = Torso(left: CGPoint(x: 0.20, y: 0.43), right: CGPoint(x: 0.24, y: 0.44))
    let previewOnly = previewBodies(rectangles: [foregroundBody, backgroundBody],
                                    torsos: [backgroundShoulders, fallbackShoulders],
                                    fallbackTorsos: [backgroundShoulders, fallbackShoulders, fallbackShoulders],
                                    faces: [foregroundFace], aspect: 1.8)
    precondition(previewOnly.count == 2 && previewOnly[0].box == backgroundBody)
    precondition(previewOnly[0].meters != nil && previewOnly[1].box.contains(fallbackShoulders.center))
    precondition(facesScreen(yaw: 0.1, pitch: 0.2, bothEyesVisible: true))
    precondition(!facesScreen(yaw: 0.9, pitch: 0, bothEyesVisible: true))
    precondition(ScreenDirection(yawDegrees: 12, pitch: 0.10, visibleEyes: 2, holdAngle: 35) == .toward)
    precondition(ScreenDirection(yawDegrees: 30, pitch: 0, visibleEyes: 2, holdAngle: 35) == .withinHoldAngle)
    precondition(ScreenDirection(yawDegrees: -35, pitch: 0, visibleEyes: 1, holdAngle: 35) == .withinHoldAngle)
    precondition(ScreenDirection(yawDegrees: 25, pitch: 0, visibleEyes: 2, holdAngle: 20) == .away)
    precondition(ScreenDirection(yawDegrees: 40, pitch: 0, visibleEyes: 2, holdAngle: 35) == .away)
    precondition(ScreenDirection(yawDegrees: 40, pitch: 0, visibleEyes: 2, holdAngle: 55) == .withinHoldAngle)
    precondition(ScreenDirection(yawDegrees: 0, pitch: -0.44, visibleEyes: 2, holdAngle: 35) == .away)
    precondition(ScreenDirection(yawDegrees: nil, pitch: 0, visibleEyes: 2, holdAngle: 35) == .unknown)
    precondition(ScreenDirection(yawDegrees: 0, pitch: 0, visibleEyes: 0, holdAngle: 35) == .unknown)
    precondition(ScreenDirection(yawDegrees: 22, pitch: 0, visibleEyes: 2, holdAngle: 35, sensitivity: .strict) == .withinHoldAngle)
    precondition(ScreenDirection(yawDegrees: 30, pitch: 0, visibleEyes: 1, holdAngle: 35, sensitivity: .sensitive) == .toward)
    precondition(ScreenDirection(yawDegrees: 40, pitch: 0, visibleEyes: 1, holdAngle: 35, sensitivity: .sensitive) == .away)
    precondition(ScreenDirection(yawDegrees: 25, pitch: 0, visibleEyes: 0, holdAngle: 55, sensitivity: .sensitive) == .unknown)
    let triggerBox = CGRect(x: 0.17, y: 0.45, width: 0.13, height: 0.16)
    var poseFace = SeenFace(boundingBox: triggerBox, yaw: NSNumber(value: Double.pi / 4), pitch: nil,
                            visibleEyes: 2, recognitionPoints: [], distantBand: nil)
    precondition(poseFace.yawForDecision == .pi / 4 && poseFace.pitchForDecision == nil)
    poseFace.preciseYaw = 0.28
    poseFace.precisePitch = -0.15
    precondition(poseFace.yawForDecision == 0.28 && poseFace.pitchForDecision == -0.15)
    let otherBox = triggerBox.offsetBy(dx: 0.52, dy: 0)
    func cameraFace(_ box: CGRect, _ direction: ScreenDirection, match: OwnerMatch? = nil,
                    band: Int? = nil) -> CameraDebug.Face {
        .init(box: box, distance: nil, match: match, direction: direction, meters: faceMeters(box.width), distantBand: band)
    }
    var faceForPreview = cameraFace(triggerBox, .toward, match: .face)
    faceForPreview.yawDegrees = 12.2
    faceForPreview.pitchDegrees = 6.3
    precondition(faceForPreview.ownerAngles == "좌우 12° · 상하 6°")
    faceForPreview.pitchDegrees = nil
    precondition(faceForPreview.ownerAngles == "좌우 12° · 상하 —")
    var sources = CoverSources()
    sources.update([cameraFace(triggerBox, .away), cameraFace(otherBox, .toward, match: .face)],
                   reach: 3, delay: 2.5, now: 1)
    precondition(sources.active.isEmpty)
    sources.update([cameraFace(triggerBox, .toward), cameraFace(otherBox, .toward)], reach: 3, delay: 2.5, now: 2)
    precondition(sources.active.count == 2)
    precondition(cameraCoverSymbols(manual: true, automatic: sources.status()) == ["✊", "👤 2"])
    sources.update([cameraFace(triggerBox, .toward)], reach: 3, delay: 2.5, now: 2.25)
    precondition(cameraCoverSymbols(manual: true, automatic: sources.status()) == ["✊", "👤 1"])
    sources.update([cameraFace(triggerBox, .away)], reach: 3, delay: 2.5, now: 2.25)
    precondition(sources.active.count == 2 && sources.active.allSatisfy(\.isHolding))
    precondition(cameraCoverSymbols(manual: false, automatic: sources.status()) == ["👤 0"])
    sources.update([cameraFace(otherBox, .unknown)], reach: 3, delay: 2.5, now: 4.74)
    precondition(sources.active.count == 2)
    sources.update([], reach: 3, delay: 2.5, now: 4.75)
    precondition(sources.active.isEmpty && cameraCoverSymbols(manual: true, automatic: sources.status()) == ["✊"])
    sources.update([cameraFace(triggerBox, .toward)], reach: 1, delay: 2.5, now: 5)
    precondition(sources.active.isEmpty)
    sources.update([cameraFace(triggerBox, .toward)], reach: 3, delay: 0, now: 5.25)
    sources.update([cameraFace(triggerBox, .away)], reach: 3, delay: 0, now: 5.5)
    precondition(sources.active.isEmpty)
    sources.update([cameraFace(triggerBox, .toward)], reach: 3, delay: 10, now: 6)
    sources.update([], reach: 3, delay: 10, now: 7)
    sources.update([cameraFace(triggerBox, .toward)], reach: 3, delay: 10, now: 8)
    precondition(sources.active.count == 1 && !sources.active[0].isHolding)
    sources.update([], reach: 3, delay: 10, now: 9)
    sources.update([], reach: 3, delay: 10, now: 18.99)
    precondition(sources.active.count == 1)
    sources.update([], reach: 3, delay: 10, now: 19)
    precondition(sources.active.isEmpty)
    sources.update([cameraFace(triggerBox, .toward, band: 2)], reach: 25, delay: 0, scannedBand: 2, now: 20)
    sources.update([], reach: 25, delay: 0, scannedBand: 3, now: 20.2)
    precondition(sources.active.count == 1 && !sources.active[0].isHolding)
    sources.update([], reach: 25, delay: 0, scannedBand: 2, now: 21.2)
    precondition(sources.active.isEmpty)
    let sideways = cameraFace(triggerBox, .withinHoldAngle)
    sources.update([sideways], reach: 3, delay: 2.5, now: 22)
    precondition(sources.active.isEmpty)
    sources.update([cameraFace(triggerBox, .toward)], reach: 3, delay: 2.5, now: 22.25)
    sources.update([sideways], reach: 3, delay: 2.5, now: 22.5)
    precondition(sources.active.count == 1 && !sources.active[0].isHolding)
    sources.update([cameraFace(triggerBox, .away)], reach: 3, delay: 2.5, now: 23)
    precondition(sources.active.count == 1 && sources.active[0].isHolding)
    sources.update([sideways], reach: 3, delay: 2.5, now: 23.25)
    precondition(sources.active.count == 1 && !sources.active[0].isHolding)
    sources.update([cameraFace(triggerBox, .away)], reach: 3, delay: 2.5, now: 24)
    sources.update([cameraFace(triggerBox, .away)], reach: 3, delay: 2.5, now: 26.5)
    precondition(sources.active.isEmpty)
    let eye = CGPoint(x: 0.77, y: 0.5), ear = CGPoint(x: 0.81, y: 0.5)
    let profileBox = inwardProfileBox(nose: CGPoint(x: 0.75, y: 0.48), eye: eye, ear: ear, aspect: 1.8)!
    precondition(inwardProfileBox(nose: CGPoint(x: 0.81, y: 0.48), eye: eye,
                                  ear: CGPoint(x: 0.75, y: 0.5), aspect: 1.8) == nil)
    let profile = CameraDebug.Face(box: profileBox, distance: nil, match: nil, direction: .toward, meters: 4, profile: true)
    sources.update([profile], reach: 3, delay: 2.5, now: 27)
    precondition(sources.active.isEmpty)
    sources.update([profile], reach: 5, delay: 0, now: 28)
    sources.update([], reach: 5, delay: 0, analyzedProfiles: false, now: 28.2)
    precondition(sources.active.count == 1 && sources.active[0].profile && sources.active[0].meters == 4)
    sources.update([], reach: 5, delay: 0, now: 28.5)
    precondition(sources.active.isEmpty)
    let meter = ThresholdMeter(frame: NSRect(x: 0, y: 0, width: 528, height: 96), range: 0...1, limits: 0.2...0.8,
                               threshold: 0.5, left: ("", .green), right: ("", .red), ends: ("", ""))
    precondition(abs(meter.value(atX: 264) - 0.5) < 0.001 && meter.value(atX: 0) == 0.2 && meter.value(atX: 600) == 0.8)
    precondition(!facesScreen(yaw: 0.8, pitch: 0, bothEyesVisible: true))
    let ob = CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)
    var track = OwnerTrack()
    precondition(track.recentFace(at: 0) == nil)
    track.mark(ob, now: 10)
    precondition(track.recentFace(at: 12) == ob)
    precondition(track.recentFace(at: 13.5) == nil)
    precondition(track.overlaps(ob.offsetBy(dx: 0.03, dy: 0.03), now: 12))
    precondition(!track.overlaps(ob.offsetBy(dx: 0, dy: 0.3), now: 12))
    precondition(!track.overlaps(ob, now: 13.01))
    let videoSize = CGSize(width: 640, height: 480)
    let previewBounds = CGRect(x: 0, y: 0, width: 480, height: 300)
    let previewBox = CGRect(x: 0.25, y: 0.5, width: 0.125, height: 0.25)
    precondition(previewRect(previewBox, frameSize: videoSize, in: previewBounds, mirrored: false) ==
                 CGRect(x: 140, y: 150, width: 50, height: 75))
    precondition(previewRect(previewBox, frameSize: videoSize, in: previewBounds, mirrored: true) ==
                 CGRect(x: 290, y: 150, width: 50, height: 75))
    precondition(abs(faceMeters(0.3) - 0.533) < 0.01 && abs(bodyMeters(0.25) - 1.0) < 0.001)
    precondition(abs(faceMeters(0.008) - 20) < 0.001 && abs(faceMeters(assumedFaceWidth / 30) - 30) < 0.001)
    precondition(abs(bodyMeters(0.25 / 30) - 30) < 0.001)
    precondition(distantFaceBands.count == 6 && distantFaceBands.allSatisfy { $0.count == 6 })
    precondition(isFist([(0.05, 0.08), (0.06, 0.09), (0.05, 0.09), (0.07, 0.08)]))
    precondition(!isFist([(0.18, 0.08), (0.2, 0.09), (0.19, 0.09), (0.17, 0.08)]))
    precondition(!isFist([(0.05, 0.08), (0.2, 0.09), (0.19, 0.09), (0.17, 0.08)]))
    precondition(isOpenHand([(0.18, 0.08), (0.2, 0.09), (0.19, 0.09), (0.17, 0.08)]))
    precondition(!isOpenHand([(0.05, 0.08), (0.06, 0.09), (0.05, 0.09), (0.07, 0.08)]))
    var hold = HandHold()
    precondition(!hold.update(fist: true, now: 0) && !hold.update(fist: true, now: 0.3) && !hold.update(fist: true, now: 0.6))
    precondition(!hold.update(fist: false, now: 0.8))
    precondition(!hold.update(fist: true, now: 0.9))
    precondition(hold.update(fist: true, now: 1.05))
    precondition(!hold.update(fist: true, now: 2.5))
    precondition(!hold.update(fist: false, now: 3.0))
    precondition(!hold.update(fist: true, now: 3.1) && !hold.update(fist: true, now: 3.4))
    precondition(!hold.update(fist: true, now: 3.7) && !hold.update(fist: true, now: 4.0))
    precondition(hold.update(fist: true, now: 4.2))
    var interrupted = HandHold()
    precondition(!interrupted.update(fist: true, now: 10))
    precondition(!interrupted.update(fist: true, now: 10.8))
    precondition(!interrupted.update(fist: false, now: 11.05))
    var brief = HandHold()
    precondition(!brief.update(fist: true, now: 0) && !brief.update(fist: false, now: 0.5) && !brief.update(fist: true, now: 1.2))
    let me = CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.25)
    let back = CGRect(x: 0.75, y: 0.6, width: 0.06, height: 0.08)
    let hw = CGPoint(x: 0.3, y: 0.45)
    // 내 손목과 겹침 → 내 손
    precondition(isOwnerHand(wrist: hw, size: 0.12, owner: me, ownerWrists: [CGPoint(x: 0.32, y: 0.43)], otherWrists: [], otherFaces: [back]))
    // 팔이 안 보여 손목이 없어도 얼굴 근처의 큰 손 → 내 손
    precondition(isOwnerHand(wrist: hw, size: 0.12, owner: me, ownerWrists: [], otherWrists: [], otherFaces: []))
    // 다른 사람 손목과 겹침 → 남의 손
    precondition(!isOwnerHand(wrist: hw, size: 0.12, owner: me, ownerWrists: [], otherWrists: [CGPoint(x: 0.31, y: 0.45)], otherFaces: []))
    precondition(!isOwnerHand(wrist: hw, size: 0.12, owner: me, ownerWrists: [CGPoint(x: 0.4, y: 0.45)], otherWrists: [CGPoint(x: 0.31, y: 0.45)], otherFaces: []))
    // 내 얼굴이 없거나, 손이 작게(멀리) 찍히거나, 다른 얼굴에 더 가까우면 → 남의 손
    precondition(!isOwnerHand(wrist: hw, size: 0.12, owner: nil, ownerWrists: [hw], otherWrists: [], otherFaces: []))
    precondition(!isOwnerHand(wrist: hw, size: 0.04, owner: me, ownerWrists: [hw], otherWrists: [], otherFaces: []))
    precondition(!isOwnerHand(wrist: CGPoint(x: 0.78, y: 0.58), size: 0.09, owner: me, ownerWrists: [], otherWrists: [], otherFaces: [back]))
    precondition(!isOwnerHand(wrist: CGPoint(x: 0.99, y: 0.45), size: 0.12, owner: CGRect(x: 0.2, y: 0.4, width: 0.1, height: 0.12), ownerWrists: [], otherWrists: [], otherFaces: []))
    precondition(sameFace(CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), CGRect(x: 0.12, y: 0.12, width: 0.2, height: 0.2)))
    precondition(!sameFace(CGRect(x: 0.1, y: 0.1, width: 0.1, height: 0.1), CGRect(x: 0.5, y: 0.5, width: 0.1, height: 0.1)))
    let torso = Torso(left: CGPoint(x: 0.7, y: 0.56), right: CGPoint(x: 0.3, y: 0.54))
    precondition(abs(torso.span - 0.4) < 0.001 && torso.center == CGPoint(x: 0.5, y: 0.55))
    let regionMask = Mask(target: .window(1), name: "영역 검사", frame: CGRect(x: 100, y: 200, width: 200, height: 150))
    regionMask.setEditing(true)
    let movedContent = CGRect(x: 135, y: 235, width: 80, height: 60)
    regionMask.panel.setFrame(regionMask.panel.frameRect(forContentRect: movedContent), display: true)
    regionMask.setEditing(false)
    precondition(regionMask.panel.frame == movedContent)
    regionMask.anchorFrame = CGRect(x: 100, y: 200, width: 400, height: 300)
    regionMask.customRegion = CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
    precondition(regionMask.controlFrame == movedContent)
    regionMask.panel.orderOut(nil)
    let left = subtract(CGRect(x: 0, y: 0, width: 100, height: 100),
                        by: CGRect(x: 25, y: 25, width: 50, height: 50))
    precondition(left.count == 4 && left.reduce(0, { $0 + $1.width * $1.height }) == 7500)
    let mask = Mask(target: .floating, name: "검사")
    mask.visibleRects = left
    mask.opacity = 0.2
    mask.color = .white
    mask.privacyBoost = 0.5
    precondition(abs(mask.tint.opacity - 0.6) < 0.001)
    mask.spotlight = true
    mask.privacyBoost = 1
    precondition(mask.tint.opacity == 1 && mask.tint.color == .white)
    precondition(!mask.tint.spotlight)
    mask.spotlight = false
    mask.spotlight = true
    precondition(!mask.tint.spotlight)
    mask.privacyBoost = 0
    precondition(mask.tint.color == .white && mask.tint.spotlight)
    mask.panel.orderFrontRegardless()
    precondition(mask.panel.isVisible && mask.panel.ignoresMouseEvents)
    let barOwner = ShadeApp()
    let bar = MaskBar(owner: barOwner)
    precondition(bar.panel.canBecomeKey)
    bar.show(mask, frame: mask.panel.frame)
    precondition(bar.panel.frame.minY >= mask.panel.frame.maxY)
    bar.slider.doubleValue = 1
    precondition(NSApp.sendAction(bar.slider.action!, to: bar.slider.target, from: bar.slider))
    precondition(mask.opacity == 1)
    mask.controlOccluders = [bar.panel.frame]
    bar.show(mask, frame: mask.panel.frame)
    precondition(!bar.panel.isVisible)
    mask.controlOccluders = []
    mask.spotlight = true
    mask.tint.pointer = CGPoint(x: 100, y: 100)
    precondition(mask.tint.spotlight)
    mask.spotlight = false
    precondition(!mask.tint.spotlight)
    let handle = MaskHandle(owner: barOwner, mask: mask)
    handle.place(near: mask.panel.frame)
    precondition(handle.panel.isVisible && handle.panel.frame.minY >= mask.panel.frame.maxY)
    mask.controlOccluders = [handle.panel.frame]
    handle.place(near: mask.panel.frame)
    precondition(!handle.panel.isVisible)
    mask.controlOccluders = []
    handle.hide()
    bar.hide()
    mask.panel.orderOut(nil)
    let shade = ShadeApp()
    shade.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    let menu = NSMenu()
    shade.menuWillOpen(menu)
    precondition(menu.items.filter(\.isSectionHeader).map(\.title) == ["가리개 추가", "가리개 관리", "시선 감지"])
    precondition(menu.items.contains(where: { $0.title == "카메라 미리보기…" && $0.action != nil }))
    let gazeItem = menu.items.first { $0.title == "시선 알리미" }!
    precondition(gazeItem.action != nil && gazeItem.state == .off)
    let gazeEffects = menu.items.first { $0.title == "시선 알리미 설정…" }!
    precondition(gazeEffects.action != nil && gazeEffects.submenu == nil)
    precondition(GazeAlertEffect(rawValue: 1) == nil)
    precondition(GazeAlertEffect.shake.respectingReducedMotion(true) == .highlight)
    let directionOwner = CGRect(x: 0.44, y: 0.40, width: 0.18, height: 0.24)
    let behind = CGRect(x: 0.53, y: 0.36, width: 0.04, height: 0.08)
    let leftOne = CGRect(x: 0.69, y: 0.35, width: 0.04, height: 0.08)
    let leftTwo = leftOne.offsetBy(dx: 0.09, dy: 0)
    let rightOne = CGRect(x: 0.32, y: 0.35, width: 0.04, height: 0.08)
    var directions = CoverSources()
    let directionalFaces = [(leftOne, 4.0), (leftTwo, 2.0), (behind, 6.0)].map { box, meters in
        CameraDebug.Face(box: box, distance: nil, match: nil, direction: .toward, meters: meters)
    }
    directions.update(Array(directionalFaces.prefix(2)), reach: 8, delay: 2, now: 1)
    precondition(directions.status(owner: directionOwner).detectedCount == 2)
    precondition(directions.status(owner: directionOwner).directionDistances == [.left: 2])
    directions.update(directionalFaces, reach: 8, delay: 2, now: 2)
    precondition(directions.status(owner: directionOwner).detectedCount == 3)
    precondition(directions.status(owner: directionOwner).directionDistances == [.left: 2, .behind: 6])
    precondition(directions.status().nearestDistance == 2)
    precondition(GazeDistanceDisplay.text(2.46) == "2.5m" && GazeDistanceDisplay.text(.infinity) == nil)
    precondition(GazeIcon.composedCharacter(" 👩🏽‍💻👤 ") == "👩🏽‍💻")
    precondition(directions.status(owner: directionOwner, mirrored: true).directionDistances == [.right: 2, .behind: 6])
    precondition(directions.status().directionDistances.isEmpty)
    directions.update([.init(box: rightOne, distance: nil, match: nil, direction: .toward, meters: 3)],
                      reach: 8, delay: 2, now: 2.5)
    precondition(directions.status(owner: directionOwner).detectedCount == 1)
    precondition(directions.status(owner: directionOwner).directionDistances == [.right: 3])
    let anchor = CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)
    let centers: [CGFloat] = [0.92, 0.70, 0.50, 0.30, 0.08, 0.62]
    let around = centers.enumerated().map { i, x in
        CameraDebug.Face(box: CGRect(x: x - 0.015, y: 0.3, width: 0.03, height: 0.04),
                         distance: nil, match: nil, direction: .toward, meters: CGFloat(i + 1))
    }
    var fine = CoverSources()
    fine.update(around, reach: 8, delay: 2, now: 1)
    let sectors = fine.status(owner: anchor)
    precondition(sectors.detectedCount == 6)
    precondition(sectors.sectorDistances == [.left: 1, .leftRear: 2, .behind: 3, .rightRear: 4, .right: 5])
    precondition(sectors.directionDistances == [.left: 1, .behind: 3, .right: 4])
    precondition(fine.status(owner: anchor, mirrored: true).sectorDistances ==
                 [.right: 1, .rightRear: 2, .behind: 3, .leftRear: 4, .left: 5])
    let boundary = around[1].box.offsetBy(dx: 0.105, dy: 0)
    precondition(GazeSector.relativeToOwner(face: boundary, owner: anchor, mirrored: false, previous: .leftRear) == .leftRear)
    precondition(GazeSector.relativeToOwner(face: boundary, owner: anchor, mirrored: false, previous: .left) == .left)
    fine.update([], reach: 8, delay: 2, now: 2)
    precondition(fine.status(owner: anchor).sectorDistances.isEmpty)
    let gazeSuite = "WindowShade.self-test.\(UUID().uuidString)"
    let gazeDefaults = UserDefaults(suiteName: gazeSuite)!
    let cadence = GazeBlinkCadence(defaults: gazeDefaults)
    let screenRect = CGRect(x: -1920, y: 30, width: 1920, height: 1080)
    for thickness in [2, 20] {
        for glow in [true, false] {
            gazeDefaults.set(thickness, forKey: GazeMonitorStyle.thicknessKey)
            gazeDefaults.set(glow, forKey: GazeMonitorStyle.glowKey)
            let style = GazeMonitorStyle(defaults: gazeDefaults)
            let bottom = GazeStripe.edgeFrame(in: screenRect, direction: .behind, style: style)
            precondition(bottom.minY == screenRect.minY + style.inset)
            for edge in [GazeDirection.left, .right] {
                let side = GazeStripe.edgeFrame(in: screenRect, direction: edge, style: style)
                precondition(side.minY == bottom.minY && side.height == screenRect.height - 2 * style.inset)
                precondition(edge == .left ? side.minX == bottom.minX : side.maxX == bottom.maxX)
                precondition(side.width == bottom.height && bottom.width == screenRect.width - 2 * style.inset)
            }
        }
    }
    gazeDefaults.removeObject(forKey: GazeMonitorStyle.thicknessKey)
    gazeDefaults.removeObject(forKey: GazeMonitorStyle.glowKey)
    let blinkPeriods = [12.0, 7.0, 3.0, 1.5, 0.8].map {
        cadence.period(for: GazeBlinkCadence.band(for: $0, keeping: nil))
    }
    precondition(zip(blinkPeriods, blinkPeriods.dropFirst()).allSatisfy { $0 > $1 })
    let justCloser = GazeBlinkCadence.band(for: 2.45, keeping: nil)
    precondition(GazeBlinkCadence.band(for: 2.54, keeping: justCloser) == justCloser)
    precondition(GazeBlinkCadence.band(for: 2.9, keeping: justCloser) != justCloser)
    precondition(GazeAlertEffect.off.respectingReducedMotion(true) == .off)
    precondition(GazeBlinkCadence.variesStrength(in: gazeDefaults))
    precondition(!gazeDefaults.bool(forKey: GazeBlinkCadence.badgeStrengthKey))
    let edge = CALayer()
    var previousBand: Int?
    for steady in [false, true] {
        var previousOpacity: Float = 0
        for distance: CGFloat in [12, 7, 4, 2, 1] {
            previousBand = cadence.apply(to: edge, distance: distance, previous: previousBand,
                                                  reduceMotion: steady, variesStrength: true)
            precondition(edge.opacity > previousOpacity && edge.opacity <= 1)
            let animation = edge.animation(forKey: "directionBlink") as? CAKeyframeAnimation
            precondition(steady ? animation == nil : (animation?.values?.first as? NSNumber)?.floatValue == edge.opacity)
            previousOpacity = edge.opacity
        }
    }
    previousBand = cadence.apply(to: edge, distance: 12, previous: previousBand,
                                          reduceMotion: true, variesStrength: false)
    precondition(edge.opacity == 1)
    previousBand = cadence.apply(to: edge, distance: nil, previous: previousBand,
                                          reduceMotion: false, variesStrength: true)
    precondition(edge.opacity == 0 && previousBand == nil && edge.animation(forKey: "directionBlink") == nil)
    // A change of speed alone must replace the animation for an already visible direction.
    GazeBlinkCadence.save(2, percent: 46, period: 0.64, in: gazeDefaults)
    GazeBlinkCadence.save(4, percent: 10, in: gazeDefaults)
    let tuned = GazeBlinkCadence(defaults: gazeDefaults)
    previousBand = tuned.apply(to: edge, distance: 4, previous: nil, reduceMotion: false, variesStrength: true)
    precondition(edge.opacity == 0.46 && edge.animation(forKey: "directionBlink")?.duration == 0.64)
    GazeBlinkCadence.save(2, period: 3.0, in: gazeDefaults)
    let slower = GazeBlinkCadence(defaults: gazeDefaults)
    previousBand = slower.apply(to: edge, distance: 4, previous: previousBand, reduceMotion: false, variesStrength: true)
    precondition(edge.opacity == 0.46 && edge.animation(forKey: "directionBlink")?.duration == 3.0)
    previousBand = slower.apply(to: edge, distance: 5, previous: previousBand, reduceMotion: true,
                                variesStrength: true, preview: true)
    precondition(previousBand == 3 && edge.opacity == 0.53 && edge.animation(forKey: "directionBlink") == nil)
    GazeBlinkCadence.save(2, in: gazeDefaults)
    let restored = GazeBlinkCadence(defaults: gazeDefaults)
    precondition(!restored.customized(2) && restored.opacity(for: 4, varies: true) == 0.10)
    GazeBlinkCadence.save(4, in: gazeDefaults)
    let ring = GazeBadgeView()
    ring.setFrameSize(GazeDistanceDisplay.directional.size)
    let allDirections = Dictionary(uniqueKeysWithValues: GazeSector.allCases.map { ($0, CGFloat(12)) })
    for icon in ["", "👤"] {
        ring.update(count: 5, status: "", icon: icon, distanceDisplay: .directional,
                    sectorDistances: allDirections, steadyBorder: true)
        let capsule = ring.subviews[0]
        let labels = ring.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }
        precondition(labels.count == (icon.isEmpty ? 5 : 3))
        for (i, label) in labels.enumerated() {
            precondition(ring.bounds.contains(label.frame) && !label.frame.intersects(capsule.frame))
            precondition(!labels.dropFirst(i + 1).contains { $0.frame.intersects(label.frame) })
        }
        let rear = labels.first { abs($0.frame.midX - capsule.frame.midX) < 1 }!
        precondition(rear.frame.maxY < capsule.frame.minY)
        let marks = capsule.layer!.sublayers!.compactMap { $0 as? CAShapeLayer }
        precondition(marks[GazeSector.behind.rawValue].path!.boundingBoxOfPath.maxY < capsule.bounds.midY)
    }
    let gaze = GazeCounterPanel(defaults: gazeDefaults)
    let gazeLabel = gaze.contentView!.subviews.first!.subviews.first as! NSTextField
    gaze.update(count: nil, status: "카메라 영상을 기다리는 중")
    precondition(gazeLabel.stringValue == "👤 –" && gazeLabel.mouseDownCanMoveWindow)
    gaze.update(count: 2, status: "")
    precondition(gazeLabel.stringValue == "👤 2")
    gaze.update(count: 0, status: "")
    precondition(gazeLabel.stringValue == "👤 0")
    if let screen = NSScreen.main {
        let visible = screen.visibleFrame
        let spot = NSPoint(x: floor(visible.midX), y: floor(visible.midY))
        gaze.setFrameOrigin(spot)
        gaze.windowDidMove(Notification(name: NSWindow.didMoveNotification))
        precondition(GazeCounterPanel(defaults: gazeDefaults).frame.origin == spot)
    }
    if !NSScreen.screens.isEmpty {
        gazeDefaults.set(GazeAlertPresentation.monitor.rawValue, forKey: GazeAlertPresentation.preference)
        let panel = GazeSettingsPanel(defaults: gazeDefaults)
        panel.present()
        precondition(panel.screenExample == nil)
        let controls = panel.contentView!.subviews.flatMap(\.subviews)
        let thickness = controls.compactMap { $0 as? NSSlider }.first { $0.accessibilityLabel() == "테두리 두께" }!
        thickness.doubleValue = 8
        precondition(thickness.sendAction(thickness.action, to: thickness.target))
        precondition(GazeMonitorStyle(defaults: gazeDefaults).thickness == 8 && panel.screenExample?.count == 3)
        let near = controls.compactMap { $0 as? NSButton }.first { $0.title == "1m" }!
        precondition(near.sendAction(near.action, to: near.target))
        precondition(panel.screenExample?[.left] == 1)
        panel.close()
        precondition(panel.screenExample == nil)
    }
    gazeDefaults.removePersistentDomain(forName: gazeSuite)
    let visibility = menu.items.first(where: { $0.title == "가리개 모두 숨기기" })!
    precondition(visibility.keyEquivalent == "d" && visibility.keyEquivalentModifierMask == [.command, .shift])
    precondition(menu.items.filter { $0.title == "아이폰 미러링" }.count == 1)
    let cameraItems = menu.items.first(where: { $0.title == "카메라 트래킹" })!.submenu!.items
    precondition(!cameraItems.contains(where: { $0.title == "트래킹 켜기" }))
    let sensitivityChoices = cameraItems.first(where: { $0.title == "시작 민감도" })!.submenu!.items
    precondition(sensitivityChoices.map(\.title) == ["엄격", "기본", "민감"])
    precondition(sensitivityChoices.filter { $0.state == .on }.map(\.title) == [StartSensitivity.current.title])
    precondition(cameraItems.compactMap { $0.view?.subviews.first as? NSSlider }.contains {
        $0.minValue == 0.5 && $0.maxValue == 30
    })
    let releaseSlider = cameraItems.compactMap { $0.view?.subviews.first as? NSSlider }.first {
        $0.accessibilityLabel() == "자동 가림 해제 대기"
    }!
    precondition(releaseSlider.minValue == 0 && releaseSlider.maxValue == 10)
    precondition(releaseSlider.doubleValue == coverReleaseDelay())
    let angleSlider = cameraItems.compactMap { $0.view?.subviews.first as? NSSlider }.first {
        $0.accessibilityLabel() == "좌우 가림 유지 각도"
    }!
    precondition(angleSlider.minValue == 10 && angleSlider.maxValue == 55)
    precondition(angleSlider.doubleValue == coverHoldAngle())
    let cameraIndicator = cameraItems.first(where: { $0.title == "가림 이유 아이콘 표시" })!
    precondition((cameraIndicator.state == .off) == UserDefaults.standard.bool(forKey: "cameraIndicatorOff"))
    let mirrorControls = menu.items.first(where: { $0.title.contains("아이폰 미러링") && $0.submenu != nil })?.submenu
    precondition(mirrorControls?.items.contains(where: { $0.title == "가리개 표시" }) == true)
    precondition(mirrorControls?.items.contains(where: { $0.title == "카메라 반응" }) == true)
    let trackingItem = mirrorControls!.items.first(where: { $0.title == "카메라 반응" })!
    precondition(NSApp.sendAction(trackingItem.action!, to: trackingItem.target, from: trackingItem))
    let trackingMenu = NSMenu()
    shade.menuWillOpen(trackingMenu)
    let trackingControls = trackingMenu.items.first(where: { $0.title.contains("아이폰 미러링") && $0.submenu != nil })!.submenu!
    precondition(trackingControls.items.first(where: { $0.title == "카메라 반응" })?.state == .on)
    let cameraControls = trackingMenu.items.first { $0.title == "카메라 트래킹" }!.submenu!
    let pause = cameraControls.items.first { $0.title == "가리개 반응 일시 정지" }!
    precondition(NSApp.sendAction(pause.action!, to: pause.target, from: pause))
    let pausedMenu = NSMenu()
    shade.menuWillOpen(pausedMenu)
    let pausedCamera = pausedMenu.items.first { $0.title == "카메라 트래킹" }!
    precondition(pausedCamera.toolTip == "카메라 꺼짐")
    precondition(pausedCamera.submenu!.items.contains { $0.title == "가리개 반응 재개" })
    precondition(mirrorControls?.items.contains(where: { $0.title.contains("흐림") }) == false)
    precondition(mirrorControls?.items.compactMap { $0.view?.subviews.first as? NSSlider }.contains(where: { $0.maxValue == 1 }) == true)
    precondition(mirrorControls?.items.first(where: { $0.title == "가리는 영역" })?.submenu?.items.contains(where: { $0.title == "아이폰 화면만 가리기" }) == true)
    precondition(mirrorControls?.items.contains(where: { $0.title == "같은 창에 새 영역 추가" }) == true)
    precondition(mirrorControls?.items.contains(where: { $0.title == "영역 직접 조절…" }) == true)
    let appearance = mirrorControls!.items.first(where: { $0.title == "모양 설정" })!.submenu!
    precondition(appearance.items.contains(where: { $0.title == "테두리 표시" }))
    precondition(appearance.items.contains(where: { $0.title == "마우스 주변 밝게" }))
    let corners = appearance.items.first { ($0.view?.subviews.first as? NSSlider)?.accessibilityLabel() == "모서리 둥글기" }!
    let cornerSlider = corners.view!.subviews.first as! NSSlider
    precondition(cornerSlider.maxValue == 28)
    cornerSlider.doubleValue = 12
    precondition(cornerSlider.sendAction(cornerSlider.action, to: cornerSlider.target))
    precondition(corners.view!.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "12pt" })
    let colors = mirrorControls!.items.first(where: { $0.title == "배경색" })!.submenu!
    precondition(colors.items.first?.title == "화면에서 색 찍기…" && colors.items.first?.action != nil)
    let navy = colors.items.first(where: { $0.title == "남색" })!
    precondition(NSApp.sendAction(navy.action!, to: navy.target, from: navy))
    let colorMenu = NSMenu()
    shade.menuWillOpen(colorMenu)
    let colorControls = colorMenu.items.first(where: { $0.title.contains("아이폰 미러링") && $0.submenu != nil })!.submenu!
    let newColors = colorControls.items.first(where: { $0.title == "배경색" })!.submenu!
    precondition(newColors.items.first(where: { $0.title == "남색" })!.state == .on)
    let customColor = newColors.items.first(where: { $0.title == "색상 선택기…" })!
    precondition(NSApp.sendAction(customColor.action!, to: customColor.target, from: customColor))
    precondition(NSColorPanel.shared.isVisible && NSColorPanel.shared.level == .popUpMenu)
    NSColorPanel.shared.orderOut(nil)
    let showItem = mirrorControls!.items.first(where: { $0.title == "가리개 표시" })!
    precondition(NSApp.sendAction(showItem.action!, to: showItem.target, from: showItem))
    let secondMenu = NSMenu()
    shade.menuWillOpen(secondMenu)
    let secondControls = secondMenu.items.first(where: { $0.title.contains("아이폰 미러링") && $0.submenu != nil })!.submenu!
    precondition(secondControls.items.first(where: { $0.title == "가리개 표시" })?.state == .off)
    print("창 위치·가리개·메뉴 생성 확인 완료")
} else {
    let app = NSApplication.shared
    let delegate = ShadeApp()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}



























