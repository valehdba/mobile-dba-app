import XCTest
@testable import MobileDBA

/// F64: reading df, /proc/loadavg, nproc, /proc/meminfo and uptime, and the rules (pure), and the fixed command over a real SSH server (same variables as PgbackrestSSHTests).
final class ServerResourcesTests: XCTestCase {
    private let linux = """
    Filesystem     1024-blocks      Used Available Capacity Mounted on
    udev               3989432         0   3989432       0% /dev
    tmpfs               804400      1984    802416       1% /run
    /dev/sda1         61255492  52000000   6000000      90% /
    /dev/sdb1        515927040 300000000 190000000      62% /var/lib/postgresql
    /dev/sdc1            999320     60000    870000       7% /boot
    tmpfs              4022000         0   4022000       0% /dev/shm
    /dev/sdd1           102400     98000      2400      98% /mnt/data disk
    /dev/loop3           63488     63488         0     100% /snap/core20/1974
    @@loadavg
    6.52 7.20 5.10 3/389 12345
    @@nproc
    2
    @@meminfo
    MemTotal:        8040000 kB
    MemAvailable:     600000 kB
    SwapTotal:       2097148 kB
    SwapFree:         500000 kB
    @@uptime
     10:31:22 up 41 days,  3:12,  1 user,  load average: 6.52, 7.20, 5.10
    """

    func testDfIsReadAndNoiseFilesystemsAreLeftOut() {
        let r = ServerResourceRules.parse(linux, dataDirectory: "/var/lib/postgresql/16/main")
        XCTAssertEqual(Set(r.filesystems.map(\.mount)), ["/", "/var/lib/postgresql", "/boot", "/mnt/data disk"], "tmpfs, udev and snap loops are not disks to watch; a mount with a space is kept whole")
        XCTAssertEqual(r.filesystems.first?.mount, "/mnt/data disk", "fullest first")
        XCTAssertEqual(r.dataFilesystem?.mount, "/var/lib/postgresql", "the longest mount that is a prefix of the data directory")
        XCTAssertEqual(ServerResources().dataFilesystem?.mount, nil)
        var root = ServerResourceRules.parse(linux); root.dataDirectory = "/srv/pg"; XCTAssertEqual(root.dataFilesystem?.mount, "/")
    }
    func testTheOtherSectionsAreRead() {
        let r = ServerResourceRules.parse(linux)
        XCTAssertEqual(r.load?.five, 7.20); XCTAssertEqual(r.cores, 2); XCTAssertEqual(r.memTotalKB, 8_040_000); XCTAssertEqual(r.memAvailableKB, 600_000)
        XCTAssertEqual(r.swapTotalKB, 2_097_148); XCTAssertEqual(r.swapFreeKB, 500_000); XCTAssertTrue(r.uptime?.contains("up 41 days") ?? false)
    }
    func testReadOnlyImagesAndLoopDevicesAreNotDisksToWatch() {
        for line in ["/dev/loop3 63488 63488 0 100% /mnt/image", "/dev/disk5s1 18570000 18000000 490000 97% /private/var/run/com.apple.security.cryptexd/mnt/x", "/dev/disk7s1 100 99 1 99% /Library/Developer/CoreSimulator/Volumes/iOS_1"] {
            XCTAssertNil(ServerResourceRules.filesystem(line), line)
        }
        XCTAssertNotNil(ServerResourceRules.filesystem("/dev/disk3s5 943000000 400000000 506000000 44% /System/Volumes/Data"))
    }
    func testAMachineWithoutProcStillGivesDisks() {
        let r = ServerResourceRules.parse("Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/disk3s1 488245288 300000000 150000000 67% /\n@@loadavg\n@@nproc\n@@meminfo\n@@uptime\n 10:31 up 3 days\n")
        XCTAssertEqual(r.filesystems.count, 1); XCTAssertNil(r.load); XCTAssertNil(r.memTotalKB); XCTAssertEqual(r.uptime, "10:31 up 3 days")
        XCTAssertTrue(ServerResourceRules.findings(r).isEmpty)
    }
    func testTheUsePercentIsUsedOverUsedPlusAvailableLikeDf() {
        let fs = ServerResourceRules.filesystem("/dev/sda1 100 90 5 95% /")!
        XCTAssertEqual(fs.fraction, 90.0 / 95.0, accuracy: 0.0001, "reserved blocks are not counted as free")
    }
    func testEqualUseIsOrderedByMountSoARefreshDoesNotShuffleTheList() {
        let out = "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/a 100 50 50 50% /b\n/dev/c 100 50 50 50% /a\n/dev/d 100 50 50 50% /c\n"
        for _ in 0 ..< 5 { XCTAssertEqual(ServerResourceRules.parse(out).filesystems.map(\.mount), ["/a", "/b", "/c"]) }
    }
    func testGarbageLinesAreIgnored() {
        for bad in ["", "total 12", "Filesystem 1024-blocks Used Available Capacity Mounted on", "a b c d e", "/dev/x 0 0 0 0% /", "/dev/x 100 50 50 50 /"] { XCTAssertNil(ServerResourceRules.filesystem(bad), bad) }
    }
    func testFindingsAreWorstFirstAndMarkTheDataDisk() {
        let r = ServerResourceRules.parse(linux, dataDirectory: "/var/lib/postgresql/16/main")
        let f = ServerResourceRules.findings(r)
        XCTAssertEqual(f.first?.severity, .critical); XCTAssertEqual(f.filter { $0.severity == .critical }.count, 2, "the 98 % disk and the load of 3.6 per core (7 % memory is only a warning): \(f.map(\.text))")
        XCTAssertTrue(f.contains { $0.severity == .warning && $0.text.contains("Only 7 % of the memory") })
        XCTAssertTrue(f.contains { $0.text.contains("/mnt/data disk is 98 % full") }); XCTAssertTrue(f.contains { $0.text.hasPrefix("/ is 90 % full") && $0.severity == .warning })
        XCTAssertFalse(f.contains { $0.text.contains("/var/lib/postgresql is") }, "62 % is fine")
        XCTAssertTrue(f.contains { $0.text.contains("Swap is 76 % used") })
        let withData = ServerResourceRules.findings(ServerResourceRules.parse(linux.replacingOccurrences(of: "62% /var/lib/postgresql", with: "96% /var/lib/postgresql").replacingOccurrences(of: "300000000 190000000", with: "495000000 10000000"), dataDirectory: "/var/lib/postgresql/16/main"))
        XCTAssertTrue(withData.contains { $0.text.contains("it holds the data directory") })
    }
    func testLoadIsPerCoreAndMemoryNeedsTheTotal() {
        func f(_ load: Double, cores: Int) -> [Severity] { var r = ServerResources(); r.load = (load, load, load); r.cores = cores; return ServerResourceRules.findings(r).map(\.severity) }
        XCTAssertEqual(f(7, cores: 8), []); XCTAssertEqual(f(13, cores: 8), [.warning]); XCTAssertEqual(f(30, cores: 8), [.critical])
        var noCores = ServerResources(); noCores.load = (50, 50, 50); XCTAssertTrue(ServerResourceRules.findings(noCores).isEmpty, "load means nothing without the core count")
    }
    func testTheCommandIsOneConstantWithNoPlaceholders() {
        let c = ServerResourceRules.command
        XCTAssertTrue(c.hasPrefix("export LC_ALL=C; df -P -k"), "exported, so df, uptime and grep really run in the C locale"); XCTAssertFalse(c.contains("\n")); XCTAssertFalse(c.contains("$(")); XCTAssertFalse(c.contains("`"))
        for part in ["@@loadavg", "@@nproc", "@@meminfo", "@@uptime"] { XCTAssertTrue(c.contains(part)) }
    }

    // MARK: over SSH (the same real OpenSSH server as PgbackrestSSHTests; the host here is a Mac, so load and memory are absent)

    private let env = ProcessInfo.processInfo.environment
    func testTheFixedCommandRunsOnARealServerAndItsDisksAreRead() async throws {
        guard env["HOLD_BKP"] != nil, let port = env["BKP_SSH_PORT"].flatMap(Int.init), let user = env["BKP_SSH_USER"], let keyFile = env["BKP_KEY_FILE"], let fp = env["BKP_FINGERPRINT"],
              let key = try? String(contentsOfFile: keyFile, encoding: .utf8) else { throw XCTSkip("HOLD_BKP / BKP_* not set") }
        let t = SSHTarget(host: "127.0.0.1", port: port, username: user, password: "", privateKey: key)
        let r = try await BackupRunner.run(t, command: ServerResourceRules.command, trusted: fp)
        let parsed = ServerResourceRules.parse(r.output, dataDirectory: NSHomeDirectory())
        XCTAssertFalse(parsed.filesystems.isEmpty, r.output.prefix(300).description)
        XCTAssertNotNil(parsed.dataFilesystem, "the home directory is on one of the listed filesystems")
        XCTAssertTrue(parsed.filesystems.allSatisfy { $0.fraction >= 0 && $0.fraction <= 1 })
        XCTAssertNotNil(parsed.uptime)
    }
}
