// drop-recovery <disk.img> (kvbox #253): takes macOS's recovery partition out of a VM disk's partition table, in
// both copies of the GPT, so the APFS container in front of it can grow into the end of a bigger disk. macOS puts
// recovery after its main container and System Integrity Protection refuses to delete it with diskutil, in the
// guest and on the host alike; an image's raw file is only bytes, so its table is edited here. A box has no use for
// recovery: it has no screen to boot into it, and kvbox backups are how a box comes back.
import Foundation

let sector = 512
// Apple_APFS_Recovery, 52637672-7900-11AA-AA11-00306543ECAC, as a GPT stores it (first three fields little-endian).
let recoveryType: [UInt8] = [0x72, 0x76, 0x63, 0x52, 0x00, 0x79, 0xAA, 0x11, 0xAA, 0x11, 0x00, 0x30, 0x65, 0x43, 0xEC, 0xAC]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write("drop-recovery: \(message)\n".data(using: .utf8)!)
    exit(1)
}

let crcTable: [UInt32] = (0..<256).map { n in
    var c = UInt32(n)
    for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    return c
}
func crc32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
    var c: UInt32 = 0xFFFF_FFFF
    for b in bytes { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
    return c ^ 0xFFFF_FFFF
}
func u32(_ b: [UInt8], _ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(b[at + $1]) << (8 * $1) } }
func u64(_ b: [UInt8], _ at: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(b[at + $1]) << (8 * $1) } }
func put32(_ b: inout [UInt8], _ at: Int, _ v: UInt32) { for i in 0..<4 { b[at + i] = UInt8((v >> (8 * i)) & 0xFF) } }

guard CommandLine.arguments.count == 2 else { fail("usage: drop-recovery <disk.img>") }
guard let file = FileHandle(forUpdatingAtPath: CommandLine.arguments[1]) else { fail("cannot open \(CommandLine.arguments[1])") }

func readAt(_ offset: UInt64, _ count: Int) -> [UInt8] {
    try! file.seek(toOffset: offset)
    return [UInt8](file.readData(ofLength: count))
}
func writeAt(_ offset: UInt64, _ bytes: [UInt8]) {
    try! file.seek(toOffset: offset)
    file.write(Data(bytes))
}

/// Rewrites one copy of the GPT (its header at `lba`) without the recovery entry; false when that copy has none.
func drop(headerAt lba: UInt64) -> Bool {
    var header = readAt(lba * UInt64(sector), sector)
    guard header.count == sector, Array(header[0..<8]) == Array("EFI PART".utf8) else { fail("no GPT header at sector \(lba)") }
    let headerSize = Int(u32(header, 12)), entriesLba = u64(header, 72)
    let count = Int(u32(header, 80)), size = Int(u32(header, 84))
    var entries = readAt(entriesLba * UInt64(sector), count * size)
    var found = false
    for i in 0..<count where Array(entries[(i * size)..<(i * size + 16)]) == recoveryType {
        for j in (i * size)..<((i + 1) * size) { entries[j] = 0 }
        found = true
    }
    guard found else { return false }
    put32(&header, 88, crc32(entries[...]))
    put32(&header, 16, 0)
    put32(&header, 16, crc32(header[0..<headerSize]))
    writeAt(entriesLba * UInt64(sector), entries)
    writeAt(lba * UInt64(sector), header)
    return true
}

let primary = readAt(UInt64(sector), sector)
let backupLba = u64(primary, 32)
let inPrimary = drop(headerAt: 1)
// The backup copy sits at the disk's old end; a disk grown since has it there still, which macOS mends at boot.
let inBackup = drop(headerAt: backupLba)
try! file.synchronize()
print(inPrimary || inBackup ? "recovery partition removed" : "no recovery partition")
