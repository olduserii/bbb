import Foundation

enum MIMETypes {
    private static let table: [String: String] = [
        // Documents & Web
        "html": "text/html; charset=utf-8",
        "htm": "text/html; charset=utf-8",
        "css": "text/css; charset=utf-8",
        "js": "application/javascript; charset=utf-8",
        "mjs": "application/javascript; charset=utf-8",
        "json": "application/json; charset=utf-8",
        "webmanifest": "application/manifest+json; charset=utf-8",
        "xml": "application/xml; charset=utf-8",
        "txt": "text/plain; charset=utf-8",
        "map": "application/json; charset=utf-8",

        // WebAssembly & Game Engine Assets
        "wasm": "application/wasm",
        "data": "application/octet-stream",
        "pck": "application/octet-stream",
        "bin": "application/octet-stream",
        "unityweb": "application/octet-stream",
        "glb": "model/gltf-binary",
        "gltf": "model/gltf+json",
        "ktx": "image/ktx",
        "ktx2": "image/ktx2",
        "dds": "image/vnd-ms.dds",

        // Images
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "webp": "image/webp",
        "avif": "image/avif",
        "gif": "image/gif",
        "svg": "image/svg+xml",
        "ico": "image/x-icon",

        // Video
        "mp4": "video/mp4",
        "webm": "video/webm",
        "ogv": "video/ogg",
        "m3u8": "application/vnd.apple.mpegurl",
        "ts": "video/mp2t",

        // Audio
        "ogg": "audio/ogg",
        "oga": "audio/ogg",
        "mp3": "audio/mpeg",
        "wav": "audio/wav",
        "m4a": "audio/mp4",
        "aac": "audio/aac",
        "flac": "audio/flac",

        // Fonts
        "woff": "font/woff",
        "woff2": "font/woff2",
        "ttf": "font/ttf",
        "otf": "font/otf"
    ]

    static func mimeType(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        return table[ext] ?? "application/octet-stream"
    }
}
