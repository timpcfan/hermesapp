import CoreGraphics
import Testing
@testable import HermesKit

@Suite("Reply media single tile layout")
struct ReplyMediaLayoutTests {
    @Test func onlySinglePicturesUseTheFittedFrame() {
        #expect(ReplyMediaLayout.usesPictureFrame(kind: .picture, single: true))
        #expect(!ReplyMediaLayout.usesPictureFrame(kind: .video, single: true))
        #expect(!ReplyMediaLayout.usesPictureFrame(kind: .picture, single: false))
        #expect(!ReplyMediaLayout.usesPictureFrame(kind: .video, single: false))
    }

    @Test func extremePicturesStillFitWithoutAPlayButtonMinimum() {
        let wide = CGSize(width: 1920, height: 240)
        let narrow = CGSize(width: 96, height: 1920)
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: wide, displayScale: 2, availableWidth: 320) == CGSize(width: 320, height: 40))
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: narrow, displayScale: 2, availableWidth: 320) == CGSize(width: 24, height: 480))
    }

    @Test func tallPictureTileHugsThePictureWidth() {
        let tall = CGSize(width: 240, height: 960)
        let full = ReplyMediaLayout.singleTileSize(pixelSize: tall, displayScale: 2, availableWidth: 480)
        #expect(full == CGSize(width: 120, height: 480))
        let column = ReplyMediaLayout.singleTileSize(pixelSize: tall, displayScale: 2, availableWidth: 280)
        #expect(column == CGSize(width: 120, height: 480))
    }

    @Test func screenshotSizedNarrowPictureHugsItsWidth() {
        // The issue screenshot: a tall narrow picture decoded for a 2x display.
        let shot = CGSize(width: 178, height: 960)
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: shot, displayScale: 2, availableWidth: 480) == CGSize(width: 89, height: 480))
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: shot, displayScale: 2, availableWidth: 280) == CGSize(width: 89, height: 480))
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: shot, displayScale: 2, availableWidth: 480, availableHeight: nil) == CGSize(width: 89, height: 480))
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: shot, displayScale: 2) == CGSize(width: 89, height: 480))
    }

    @Test func narrowWindowShrinksThePictureAndItsTile() {
        let tall = CGSize(width: 240, height: 960)
        let size = ReplyMediaLayout.singleTileSize(pixelSize: tall, displayScale: 2, availableWidth: 100)
        #expect(size == CGSize(width: 100, height: 400))
    }

    @Test func widePictureUsesTheOfferedWidth() {
        let wide = CGSize(width: 960, height: 240)
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: wide, displayScale: 2, availableWidth: 480) == CGSize(width: 480, height: 120))
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: wide, displayScale: 2, availableWidth: 280) == CGSize(width: 280, height: 70))
    }

    @Test func squarePictureStaysSquare() {
        let square = CGSize(width: 400, height: 400)
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: square, displayScale: 2, availableWidth: 480) == CGSize(width: 480, height: 480))
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: square, displayScale: 2, availableWidth: 182) == CGSize(width: 182, height: 182))
    }

    @Test func offeredHeightAlsoCapsTheTile() {
        let tall = CGSize(width: 240, height: 960)
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: tall, displayScale: 2, availableWidth: 480, availableHeight: 200) == CGSize(width: 50, height: 200))
        let wide = CGSize(width: 960, height: 240)
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: wide, displayScale: 2, availableWidth: 480, availableHeight: 200) == CGSize(width: 480, height: 120))
    }

    @Test func smallPictureStillFillsTheCap() {
        let small = CGSize(width: 100, height: 100)
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: small, displayScale: 2, availableWidth: 480) == CGSize(width: 480, height: 480))
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: small, displayScale: 2, availableWidth: 320) == CGSize(width: 320, height: 320))
    }

    @Test func invalidInputsHaveSafeSizes() {
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: .zero, displayScale: 2, availableWidth: 480) == .zero)
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: CGSize(width: 240, height: 960), displayScale: 0, availableWidth: 480) == CGSize(width: 120, height: 480))
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: CGSize(width: 240, height: 960), displayScale: 2, availableWidth: 0) == .zero)
        #expect(ReplyMediaLayout.singleTileSize(pixelSize: CGSize(width: 240, height: 960), displayScale: 2, availableWidth: .infinity) == CGSize(width: 120, height: 480))
    }
}
