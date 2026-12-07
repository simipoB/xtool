import Foundation

/// Writes Apple "BOMStore" files, the container format of compiled asset catalogs (`Assets.car`).
///
/// A BOM file is a list of numbered blocks plus a table of named variables pointing at blocks.
/// All BOM-level integers are big-endian. Trees are B+trees whose leaves hold
/// (value block, key block) pairs.
struct BOMWriter {
    private var blocks: [Data] = [Data()]  // block 0 is the null block
    private var variables: [(name: String, block: UInt32)] = []
    /// Identical tree values share one block (e.g. the same app icon stored for iPhone and iPad).
    private var valueBlocks: [Data: UInt32] = [:]

    /// Entries per tree leaf. A leaf block is 12 header bytes plus 8 bytes per entry.
    static let leafCapacity = 500

    @discardableResult
    mutating func addBlock(_ data: Data) -> UInt32 {
        blocks.append(data)
        return UInt32(blocks.count - 1)
    }

    mutating func setVariable(_ name: String, block: UInt32) {
        variables.append((name, block))
    }

    /// Adds a tree whose entries are given in key order.
    mutating func addTree(
        _ entries: [(key: Data, value: Data)],
        blockSize: UInt32 = 4096,
        unknown: UInt8 = 0
    ) -> UInt32 {
        var leaves: [(index: UInt32, lastKey: UInt32)] = []
        let pages = stride(from: 0, to: max(entries.count, 1), by: Self.leafCapacity).map {
            Array(entries[$0..<min($0 + Self.leafCapacity, entries.count)])
        }
        // Reserve leaf block numbers first so each leaf can link to its neighbours.
        let leafIndices = pages.map { _ in addBlock(Data()) }
        for (pageNumber, page) in pages.enumerated() {
            var pairs: [(UInt32, UInt32)] = []
            for entry in page {
                let value: UInt32
                if let existing = valueBlocks[entry.value] {
                    value = existing
                } else {
                    value = addBlock(entry.value)
                    valueBlocks[entry.value] = value
                }
                let key = addBlock(entry.key)
                pairs.append((value, key))
            }
            let forward = pageNumber + 1 < leafIndices.count ? leafIndices[pageNumber + 1] : 0
            let backward = pageNumber > 0 ? leafIndices[pageNumber - 1] : 0
            var data = Data()
            data.appendBE(UInt16(1))
            data.appendBE(UInt16(pairs.count))
            data.appendBE(forward)
            data.appendBE(backward)
            for (value, key) in pairs {
                data.appendBE(value)
                data.appendBE(key)
            }
            data.pad(toAtLeast: Int(blockSize))
            blocks[Int(leafIndices[pageNumber])] = data
            leaves.append((leafIndices[pageNumber], pairs.last?.1 ?? 0))
        }

        let root: UInt32
        if leaves.count == 1 {
            root = leaves[0].index
        } else {
            // One branch level: each entry points at a leaf, keyed by that leaf's last key.
            var data = Data()
            data.appendBE(UInt16(0))
            data.appendBE(UInt16(leaves.count))
            data.appendBE(UInt32(0))
            data.appendBE(UInt32(0))
            for leaf in leaves {
                data.appendBE(leaf.index)
                data.appendBE(leaf.lastKey)
            }
            data.pad(toAtLeast: Int(blockSize))
            root = addBlock(data)
        }

        var header = Data()
        header.append(contentsOf: Array("tree".utf8))
        header.appendBE(UInt32(1))
        header.appendBE(root)
        header.appendBE(blockSize)
        header.appendBE(UInt32(entries.count))
        header.append(unknown)
        return addBlock(header)
    }

    func serialize() -> Data {
        var out = Data(count: 512)
        var addresses: [(UInt32, UInt32)] = [(0, 0)]
        for block in blocks.dropFirst() {
            if block.isEmpty {
                addresses.append((0, 0))
                continue
            }
            addresses.append((UInt32(out.count), UInt32(block.count)))
            out.append(block)
            out.pad(toMultipleOf: 16)
        }

        var vars = Data()
        vars.appendBE(UInt32(variables.count))
        for variable in variables {
            let name = Array(variable.name.utf8)
            vars.appendBE(variable.block)
            vars.append(UInt8(name.count))
            vars.append(contentsOf: name)
        }
        let varsOffset = UInt32(out.count)
        out.append(vars)

        var index = Data()
        index.appendBE(UInt32(addresses.count))
        for (address, length) in addresses {
            index.appendBE(address)
            index.appendBE(length)
        }
        let indexOffset = UInt32(out.count)
        out.append(index)

        var header = Data()
        header.append(contentsOf: Array("BOMStore".utf8))
        header.appendBE(UInt32(1))
        header.appendBE(UInt32(addresses.count - 1))
        header.appendBE(indexOffset)
        header.appendBE(UInt32(index.count))
        header.appendBE(varsOffset)
        header.appendBE(UInt32(vars.count))
        out.replaceSubrange(0..<header.count, with: header)
        return out
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: Float) {
        appendLE(value.bitPattern)
    }

    mutating func appendLE(_ value: Double) {
        appendLE(value.bitPattern)
    }

    mutating func appendFourCC(_ code: String) {
        append(contentsOf: Array(code.utf8))
    }

    /// Appends `string` as UTF-8 in a zero-filled field of `length` bytes (truncated if needed).
    mutating func appendFixedString(_ string: String, length: Int) {
        var bytes = Array(string.utf8.prefix(length - 1))
        bytes += Array(repeating: 0, count: length - bytes.count)
        append(contentsOf: bytes)
    }

    mutating func pad(toAtLeast length: Int) {
        if count < length { append(Data(count: length - count)) }
    }

    mutating func pad(toMultipleOf alignment: Int) {
        let remainder = count % alignment
        if remainder != 0 { append(Data(count: alignment - remainder)) }
    }
}
