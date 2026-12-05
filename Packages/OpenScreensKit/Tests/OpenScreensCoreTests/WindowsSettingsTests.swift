import CoreGraphics
import Foundation
import Testing
@testable import OpenScreensCore

/// What a Windows PC's settings ask Remote Desktop for: how much of Windows'
/// look to keep, the scale Windows draws at and the desktop it is given.
@Suite struct WindowsSettingsTests {

    @Test func aComputerSavedBeforeTheseSettingsKeepsWindowsAsItWas() throws {
        // Everything of Windows' look, at 100%, on a desktop of the view's
        // points: what every earlier version asked for.
        let saved = #"{"quality":"standard","resolution":"matchWindow"}"#
        let settings = try JSONDecoder().decode(ConnectionSettings.self, from: Data(saved.utf8))
        #expect(settings.windowsLook == WindowsLook())
        #expect(settings.windowsScale == 100)
        #expect(!settings.windowsFullResolution)
        let look = settings.windowsLook
        #expect(look.wallpaper && look.windowContentsWhileDragging && look.animations
            && look.visualStyles && look.fontSmoothing)
    }

    @Test func theChoicesAreKeptWithTheComputer() throws {
        var settings = ConnectionSettings.defaults(for: .windows)
        settings.windowsLook.wallpaper = false
        settings.windowsLook.animations = false
        settings.windowsScale = 135
        settings.windowsFullResolution = true
        let kept = try JSONDecoder().decode(
            ConnectionSettings.self, from: JSONEncoder().encode(settings))
        #expect(kept == settings)
    }

    @Test func aLookWithPartsMissingKeepsThoseParts() throws {
        let look = try JSONDecoder().decode(WindowsLook.self, from: Data(#"{"wallpaper":false}"#.utf8))
        #expect(look == WindowsLook(wallpaper: false))
    }

    @Test func aScaleWindowsCannotDrawAtIsBroughtWithinItsRange() throws {
        #expect(ConnectionSettings(windowsScale: 50).windowsScale == 100)
        #expect(ConnectionSettings(windowsScale: 900).windowsScale == 500)
        let saved = #"{"windowsScale":20}"#
        #expect(try JSONDecoder().decode(ConnectionSettings.self, from: Data(saved.utf8)).windowsScale == 100)
    }

    @Test func withoutFullResolutionTheDesktopHasAPixelToAPoint() {
        let settings = ConnectionSettings(windowsScale: 150)
        #expect(settings.windowsPixelsPerPoint(displayScale: 2) == 1)
        #expect(settings.windowsScalePercent(displayScale: 2) == 150)
        #expect(settings.windowsDesktopSize(fitting: CGSize(width: 1440, height: 900), displayScale: 2)
            == CGSize(width: 1440, height: 900))
    }

    @Test func fullResolutionGivesWindowsEveryPixelAndTheScaleToMatch() {
        // A Retina Mac: twice the pixels, drawn twice as large, looks the
        // same size and is sharp.
        let settings = ConnectionSettings(windowsFullResolution: true)
        #expect(settings.windowsDesktopSize(fitting: CGSize(width: 1440, height: 900), displayScale: 2)
            == CGSize(width: 2880, height: 1800))
        #expect(settings.windowsScalePercent(displayScale: 2) == 200)
        // A scale of the person's own is drawn larger again.
        var larger = settings
        larger.windowsScale = 125
        #expect(larger.windowsScalePercent(displayScale: 2) == 250)
    }

    @Test func fullResolutionOnAScreenWithAPixelToThePointChangesNothing() {
        let settings = ConnectionSettings(windowsScale: 125, windowsFullResolution: true)
        #expect(settings.windowsPixelsPerPoint(displayScale: 1) == 1)
        #expect(settings.windowsScalePercent(displayScale: 1) == 125)
        #expect(settings.windowsDesktopSize(fitting: CGSize(width: 1280, height: 800), displayScale: 1)
            == CGSize(width: 1280, height: 800))
    }

    @Test func aDesktopNeverHasMorePixelsThanWindowsCanDrawLargeEnoughFor() {
        // 200% on a screen with three pixels to the point would be 600%;
        // Windows goes to 500, so the desktop gets two and a half pixels to
        // the point and is drawn at 500%: still 200% of the points.
        let settings = ConnectionSettings(windowsScale: 200, windowsFullResolution: true)
        #expect(settings.windowsPixelsPerPoint(displayScale: 3) == 2.5)
        #expect(settings.windowsScalePercent(displayScale: 3) == 500)
    }

    @Test func aPhoneStillGetsADesktopWideEnoughToWorkOn() throws {
        // An iPhone held upright, with every pixel: the smallest desktop is
        // as many points wide as without, in three times the pixels.
        let settings = ConnectionSettings(windowsFullResolution: true)
        let size = try #require(
            settings.windowsDesktopSize(fitting: CGSize(width: 393, height: 852), displayScale: 3))
        #expect(size.width == CGFloat(720 * 3))
        #expect(settings.windowsScalePercent(displayScale: 3) == 300)
    }
}
