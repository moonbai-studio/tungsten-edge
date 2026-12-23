import CoreGraphics
import Foundation

struct CGWindowList: RandomAccessCollection {
    struct Row {
        fileprivate let dictionary: CFDictionary

        func number(for key: CFString) -> NSNumber? {
            Self.number(in: dictionary, for: key)
        }

        var bounds: CGRect? {
            guard let value = Self.value(in: dictionary, for: kCGWindowBounds),
                  CFGetTypeID(value) == CFDictionaryGetTypeID() else { return nil }
            return Self.rectangle(from: unsafeDowncast(value, to: CFDictionary.self))
        }

        static func rectangle(from dictionary: CFDictionary) -> CGRect? {
            // Core Graphics can raise an Objective-C exception on nonnumeric coordinates.
            for key in rectangleKeys where number(in: dictionary, for: key) == nil {
                return nil
            }
            return CGRect(dictionaryRepresentation: dictionary)
        }

        private static let rectangleKeys: [CFString] = ["X", "Y", "Width", "Height"].map { $0 as CFString }

        private static func number(in dictionary: CFDictionary, for key: CFString) -> NSNumber? {
            guard let value = value(in: dictionary, for: key) else { return nil }
            let type = CFGetTypeID(value)
            guard type == CFNumberGetTypeID() || type == CFBooleanGetTypeID() else { return nil }
            return unsafeDowncast(value, to: NSNumber.self)
        }

        private static func value(in dictionary: CFDictionary, for key: CFString) -> CFTypeRef? {
            guard let pointer = CFDictionaryGetValue(dictionary, Unmanaged.passUnretained(key).toOpaque()) else {
                return nil
            }
            return Unmanaged<CFTypeRef>.fromOpaque(pointer).takeUnretainedValue()
        }
    }

    private let array: CFArray
    let startIndex = 0
    let endIndex: Int

    init?(_ array: CFArray?) {
        guard let array else { return nil }
        let count = CFArrayGetCount(array)
        // A non-dictionary row invalidates the entire capture, including rows before it.
        for index in 0..<count {
            guard let pointer = CFArrayGetValueAtIndex(array, index),
                  CFGetTypeID(Unmanaged<CFTypeRef>.fromOpaque(pointer).takeUnretainedValue()) == CFDictionaryGetTypeID()
            else { return nil }
        }
        self.array = array
        self.endIndex = count
    }

    subscript(index: Int) -> Row {
        precondition(indices.contains(index))
        let pointer = CFArrayGetValueAtIndex(array, index)!
        return Row(dictionary: Unmanaged<CFDictionary>.fromOpaque(pointer).takeUnretainedValue())
    }
}
