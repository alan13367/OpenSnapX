import CoreGraphics

/// Validate the allocation plan before resizing or creating a backdrop bitmap.
enum ImageRenderGeometry {
    static let maximumDimension = 200_000
    static let maximumPixelCount = 100_000_000

    static func validate(_ size: CGSize) throws {
        guard size.width.isFinite, size.height.isFinite,
              size.width >= 1, size.height >= 1,
              size.width <= CGFloat(maximumDimension), size.height <= CGFloat(maximumDimension),
              ceil(size.width) <= CGFloat(maximumPixelCount) / ceil(size.height) else {
            throw OpenSnapXError.captureFailed("The requested image is too large to render safely.")
        }
    }

    static func backdropSize(content: CGSize, configuration: BackdropConfiguration) throws -> CGSize {
        guard configuration.padding.isFinite else {
            throw OpenSnapXError.captureFailed("The backdrop size is invalid.")
        }
        let padding = max(0, configuration.padding)
        var size = CGSize(width: content.width + padding * 2, height: content.height + padding * 2)
        let aspect: CGFloat?
        switch configuration.aspect {
        case .automatic: aspect = nil
        case .square: aspect = 1
        case .fourByThree: aspect = 4.0 / 3.0
        case .sixteenByNine: aspect = 16.0 / 9.0
        }
        if let aspect {
            if size.width / size.height > aspect { size.height = size.width / aspect }
            else { size.width = size.height * aspect }
        }
        try validate(size)
        return size
    }
}
