import BubbleCore
import XCTest
@testable import BubbleNet

/// A phone whose cameras can be broken, and which takes its time.
private final class FakeHardware: CameraHardware, @unchecked Sendable {
    let log = Live<[String]>([])
    let broken = Live<Set<String>>([])
    let running = Live<String?>(nil)
    var slow = 0.0
    private let inside = Live(0)
    let crossed = Live(false)

    static func name(_ wish: CameraWish) -> String { "\(wish.front ? "front" : "back") \(wish.height)" }
    private func alone(_ work: () -> Void) {
        inside.update { $0 += 1 }
        if inside.value > 1 { crossed.update { $0 = true } }
        Thread.sleep(forTimeInterval: slow)
        work()
        inside.update { $0 -= 1 }
    }

    var isRunning: Bool { running.value != nil }
    func stop() {
        alone {
            log.update { $0.append("stop") }
            running.update { $0 = nil }
        }
    }

    func start(_ wish: CameraWish) throws {
        let name = Self.name(wish)
        alone { log.update { $0.append(name) } }
        if broken.value.contains(name) { throw NSError(domain: "Camera", code: 1) }
        running.update { $0 = name }
    }
}

final class CameraSwitchTests: XCTestCase {
    private let front = CameraWish(front: true, height: 720), back = CameraWish(front: false, height: 720)

    private func rig() -> (FakeHardware, CameraSwitch, Live<[CameraWish?]>) {
        let hardware = FakeHardware(), said = Live<[CameraWish?]>([])
        return (hardware, CameraSwitch(hardware) { running in said.update { $0.append(running) } }, said)
    }

    /// What crashed: the second camera was added while the first was still there.
    func testTheOldCameraHasStoppedBeforeTheNewOneStarts() async {
        let (hardware, camera, said) = rig()
        camera.want(front)
        camera.want(back)
        _ = await eventually { hardware.running.value == "back 720" && said.value.last == .some(self.back) }
        let log = hardware.log.value
        XCTAssertTrue(log == ["front 720", "stop", "back 720"] || log == ["back 720"], "\(log)")
        camera.want(nil)
        let off = await eventually { hardware.running.value == nil }
        XCTAssertTrue(off)
        XCTAssertEqual(hardware.log.value.last, "stop")
    }

    func testManyQuickTapsEndWhereTheLastOneSays() async {
        let (hardware, camera, _) = rig()
        hardware.slow = 0.01
        camera.want(front)
        for tap in 1...20 { camera.want(tap.isMultiple(of: 2) ? front : back) }
        let there = await eventually { hardware.running.value == "front 720" }
        XCTAssertTrue(there)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(hardware.running.value, "front 720")
        XCTAssertFalse(hardware.crossed.value, "one at a time")
        XCTAssertLessThan(hardware.log.value.count, 10, "those in between are left out")
    }

    func testACameraThatDoesNotStartGivesTheOldOneBack() async {
        let (hardware, camera, said) = rig()
        camera.want(front)
        _ = await eventually { said.value.count == 1 }
        hardware.broken.update { $0 = ["back 720"] }
        camera.want(back)
        let returned = await eventually { said.value.count == 2 }
        XCTAssertTrue(returned)
        XCTAssertEqual(said.value.last, .some(front))
        XCTAssertEqual(hardware.running.value, "front 720")
        XCTAssertEqual(camera.wish, front, "the next tap tries the other one again")
        // Neither: said once, and nothing goes on trying.
        hardware.broken.update { $0 = ["back 720", "front 720"] }
        camera.want(back)
        _ = await eventually { said.value.count == 3 }
        XCTAssertEqual(said.value.last, .some(nil))
        XCTAssertNil(camera.wish)
        let tries = hardware.log.value.count
        camera.check()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(hardware.log.value.count, tries)
    }

    func testAnotherSizeOfTheSameCameraDoesNotStopIt() async {
        let (hardware, camera, said) = rig()
        camera.want(front)
        camera.want(front)
        _ = await eventually { said.value.count == 1 }
        camera.want(CameraWish(front: true, height: 1080))
        _ = await eventually { hardware.running.value == "front 1080" }
        XCTAssertEqual(hardware.log.value, ["front 720", "front 1080"])
        hardware.broken.update { $0 = ["front 720"] }
        camera.want(front)
        _ = await eventually { said.value.count == 3 }
        XCTAssertEqual(hardware.running.value, "front 1080", "and back when the size does not work")
    }

    func testAfterAnotherAppHadTheCamera() async {
        let (hardware, camera, _) = rig()
        camera.want(back)
        _ = await eventually { hardware.isRunning }
        camera.check()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(hardware.log.value, ["back 720"], "it runs: nothing to do")
        hardware.running.update { $0 = nil }
        camera.check()
        let again = await eventually { hardware.running.value == "back 720" }
        XCTAssertTrue(again)
        // Turned off meanwhile: it stays off.
        camera.want(nil)
        camera.check()
        _ = await eventually { !hardware.isRunning }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(hardware.isRunning)
    }

    /// iOS gives it back a moment later than it says, or it runs and brings nothing.
    func testACameraThatDoesNotComeBackAtOnceIsTriedAgain() async {
        let (hardware, camera, said) = rig()
        camera.want(front)
        _ = await eventually { said.value.count == 1 }
        hardware.running.update { $0 = nil }
        hardware.broken.update { $0 = ["front 720"] }
        camera.check()
        camera.check()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(said.value.count, 1, "nobody is told yet")
        XCTAssertEqual(camera.wish, front)
        hardware.broken.update { $0 = [] }
        camera.check()
        let again = await eventually { hardware.running.value == "front 720" }
        XCTAssertTrue(again)

        // Never: three tries, one word, and it is quiet.
        hardware.running.update { $0 = nil }
        hardware.broken.update { $0 = ["front 720"] }
        for _ in 0..<8 { camera.check() }
        let told = await eventually { said.value.last == .some(nil) }
        XCTAssertTrue(told)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(said.value.filter { $0 == nil }.count, 1)
        XCTAssertNil(camera.wish)
        // And a tap tries as before.
        hardware.broken.update { $0 = [] }
        camera.want(back)
        let tapped = await eventually { hardware.running.value == "back 720" }
        XCTAssertTrue(tapped)
    }

    // MARK: Formats

    private func format(_ width: Int, _ height: Int, _ rates: [ClosedRange<Double>], plain: Bool = true) -> CameraFormat {
        CameraFormat(width: width, height: height, rates: rates, isPlain: plain)
    }

    func testTheFramesASecondAlwaysLieInARangeOfTheFormat() throws {
        // Only fast ranges, a gap where 30 would be, HDR, and one that is slower.
        let all = [format(1280, 720, [60...120]), format(1280, 720, [2...24, 60...60]), format(1280, 720, [1...30], plain: false),
                   format(1920, 1080, [1...60]), format(1920, 1080, [2...30]), format(1920, 1440, [1...30])]
        var best = try XCTUnwrap(CameraFormat.best(all, height: 720))
        XCTAssertEqual(best.index, 4, "nothing at 720p does 30: the next size, and not the one for slow motion")
        XCTAssertEqual(best.fastest, 30)
        XCTAssertEqual(best.slowest, 24, "more light for each frame in the dark")
        best = try XCTUnwrap(CameraFormat.best([all[0], all[1]], height: 720))
        XCTAssertEqual(best.index, 1)
        XCTAssertEqual(best.fastest, 24)
        XCTAssertEqual(best.slowest, 24)
        best = try XCTUnwrap(CameraFormat.best([format(1280, 720, [30...60])], height: 720))
        XCTAssertEqual(best.slowest, 30, "never below what it does")
        XCTAssertNil(CameraFormat.best([all[0], all[2]], height: 720), "none that fits is no camera, not an exception")
        for height in [720, 1080] {
            let found = try XCTUnwrap(CameraFormat.best(all, height: height))
            XCTAssertTrue(all[found.index].rates.contains { $0.contains(found.fastest) && $0.contains(found.slowest) })
        }
    }
}
