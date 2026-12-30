import Foundation
import Metal

/// The weights of PP-OCRv6 medium, as `Scripts/build-screen-text-model.py`
/// packs them. The GPU reads the file itself, mapped into memory: nothing is
/// copied, and macOS can drop the pages whenever it needs the room.
final class ScreenTextModel {
    struct Tensor {
        let offset: Int
        let shape: [Int]
    }

    let weights: MTLBuffer
    let tensors: [String: Tensor]
    let numbers: [String: Int]
    /// What each class of the reader stands for; the first is "nothing".
    let characters: [String]
    let alphabet: Set<Character>

    private struct Header: Decodable {
        struct Entry: Decodable {
            let shape: [Int]
            let offset: Int
            let bytes: Int
        }

        let tensors: [String: Entry]
        let numbers: [String: Int]
        let characters: [String]
    }

    init(contentsOf url: URL, device: MTLDevice) throws {
        let file = open(url.path, O_RDONLY)
        guard file >= 0 else { throw ScreenTextError.badModel }
        defer { close(file) }
        var status = stat()
        guard fstat(file, &status) == 0, status.st_size > 8 else { throw ScreenTextError.badModel }
        let size = Int(status.st_size), pages = (size + Int(getpagesize()) - 1) / Int(getpagesize()) * Int(getpagesize())
        guard let start = mmap(nil, pages, PROT_READ, MAP_PRIVATE, file, 0), start != MAP_FAILED else { throw ScreenTextError.noMemory }
        guard let weights = device.makeBuffer(bytesNoCopy: start, length: pages, options: .storageModeShared, deallocator: { munmap($0, $1) }) else {
            munmap(start, pages)
            throw ScreenTextError.noMemory
        }
        self.weights = weights

        let length = Int(start.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        guard memcmp(start, "SCTX", 4) == 0, size > 8 + length else { throw ScreenTextError.badModel }
        let header = try JSONDecoder().decode(Header.self, from: Data(bytes: start + 8, count: length))
        numbers = header.numbers
        characters = [""] + header.characters
        alphabet = Set(header.characters.compactMap(\.first))
        tensors = try header.tensors.mapValues { entry in
            guard entry.offset >= 0, entry.bytes >= 0, 8 + length + entry.offset + entry.bytes <= size else { throw ScreenTextError.badModel }
            return Tensor(offset: 8 + length + entry.offset, shape: entry.shape)
        }
    }
}

enum ScreenTextError: LocalizedError {
    case noGPU, noMemory, badModel, badPicture

    var errorDescription: String? {
        switch self {
        case .noGPU: "Text recognition needs a Metal 4 GPU."
        case .noMemory: "There wasn't enough graphics memory to read the text."
        case .badModel: "The text recognition model is damaged."
        case .badPicture: "The picture could not be read."
        }
    }
}
