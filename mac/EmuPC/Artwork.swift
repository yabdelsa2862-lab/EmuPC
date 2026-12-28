// SPDX-License-Identifier: GPL-3.0-or-later

import ImageIO
import SwiftUI

/// Pictures at the size they are shown, from disk or Steam's public image server.
actor ArtStore {
    static let shared = ArtStore()
    private let cache = NSCache<NSString, CGImage>()

    func image(_ sources: [URL], pixels: Int) async -> CGImage? {
        for url in sources {
            let key = "\(pixels) \(url.absoluteString)" as NSString
            if let image = cache.object(forKey: key) { return image }
            let data: Data?
            if url.isFileURL { data = try? Data(contentsOf: url) } else {
                let answer = try? await URLSession.shared.data(from: url)
                data = (answer?.1 as? HTTPURLResponse)?.statusCode == 200 ? answer?.0 : nil
            }
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
                           kCGImageSourceCreateThumbnailWithTransform: true] as [CFString: Any]
            guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { continue }
            cache.setObject(image, forKey: key)
            return image
        }
        return nil
    }
}

struct Art<Placeholder: View>: View {
    let sources: [URL]
    let pixels: Int
    var mode: ContentMode = .fill
    @ViewBuilder let placeholder: Placeholder
    @State private var image: CGImage?
    @State private var missing = false

    var body: some View {
        ZStack {
            if let image { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: mode).transition(.opacity) }
            else if missing { placeholder }
        }
        .task(id: sources) {
            image = await ArtStore.shared.image(sources, pixels: pixels)
            missing = image == nil
        }
    }
}
