import AppKit
import UniformTypeIdentifiers

struct ImageExport {
    enum Failure: Error { case unavailable }

    let data: Data
    let type: ImageType

    static func load(_ reference: String, from images: any ImageStore) async throws -> ImageExport {
        guard ImageReference.isOurs(reference), let url = await images.url(for: reference) else { throw Failure.unavailable }
        let data = try Data(contentsOf: url)
        guard let type = ImageType(sniffing: data) else { throw Failure.unavailable }
        return ImageExport(data: data, type: type)
    }

    var suggestedName: String { "Image.\(type.fileExtension)" }

    var contentType: UTType { UTType(filenameExtension: type.fileExtension) ?? .image }

    func write(to destination: URL) throws {
        try data.write(to: destination, options: .atomic)
    }
}

// The web view's own image items, Download Image among them, do nothing here.
enum ImageMenu {
    static let saveTitle = "Save Image…"

    static func make(for reference: String, target: AnyObject, action: Selector) -> NSMenu? {
        guard ImageReference.isOurs(reference) else { return nil }
        let menu = NSMenu()
        let item = NSMenuItem(title: saveTitle, action: action, keyEquivalent: "")
        item.target = target
        item.representedObject = reference
        menu.addItem(item)
        return menu
    }
}
