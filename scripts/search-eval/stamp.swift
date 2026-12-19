// Copies each benchmark photo with its assigned capture date and GPS written into the EXIF (losslessly: ImageIO
// copies the JPEG data and replaces only the metadata), named coco-<id>.jpg so results map back to COCO ids.
// Usage: xcrun swift scripts/search-eval/stamp.swift <manifest.json> <originals dir> <out dir>
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 4 else { print("usage: stamp.swift manifest originals out"); exit(2) }
let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[1]))) as! [String: Any]
let src = URL(fileURLWithPath: args[2]), out = URL(fileURLWithPath: args[3])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
var written = 0
for e in manifest["images"] as! [[String: Any]] {
    let id = e["id"] as! Int
    let dest = out.appendingPathComponent(String(format: "coco-%012d.jpg", id))
    if FileManager.default.fileExists(atPath: dest.path) { continue }
    let iso = e["date"] as! String                       // 2025-04-18T14:03:22, local time
    let exifDate = iso.replacingOccurrences(of: "-", with: ":").replacingOccurrences(of: "T", with: " ")
    guard let source = CGImageSourceCreateWithURL(src.appendingPathComponent(e["file"] as! String) as CFURL, nil) else {
        print("can't read \(e["file"]!)"); exit(1)
    }
    let meta = CGImageMetadataCreateMutable()
    func set(_ dict: CFString, _ key: CFString, _ value: Any) {
        guard CGImageMetadataSetValueMatchingImageProperty(meta, dict, key, value as CFTypeRef) else {
            print("can't set \(key) for \(id)"); exit(1)
        }
    }
    set(kCGImagePropertyExifDictionary, kCGImagePropertyExifDateTimeOriginal, exifDate)
    set(kCGImagePropertyExifDictionary, kCGImagePropertyExifDateTimeDigitized, exifDate)
    set(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFDateTime, exifDate)
    if let lat = e["lat"] as? Double, let lon = e["lon"] as? Double {
        set(kCGImagePropertyGPSDictionary, kCGImagePropertyGPSLatitude, abs(lat))
        set(kCGImagePropertyGPSDictionary, kCGImagePropertyGPSLatitudeRef, lat >= 0 ? "N" : "S")
        set(kCGImagePropertyGPSDictionary, kCGImagePropertyGPSLongitude, abs(lon))
        set(kCGImagePropertyGPSDictionary, kCGImagePropertyGPSLongitudeRef, lon >= 0 ? "E" : "W")
    }
    let tmp = dest.appendingPathExtension("part")
    guard let d = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { exit(1) }
    var err: Unmanaged<CFError>?
    guard CGImageDestinationCopyImageSource(d, source, [kCGImageDestinationMetadata: meta,
                                                         kCGImageDestinationMergeMetadata: true] as CFDictionary, &err) else {
        print("copy failed for \(id): \(String(describing: err?.takeRetainedValue()))"); exit(1)
    }
    try FileManager.default.moveItem(at: tmp, to: dest)
    written += 1
}
print("stamped \(written) photos into \(out.path)")
