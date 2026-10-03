import CoreGraphics

enum EditorToolbarCommand {
    case copyRendered
    case saveRendered
    case shareRendered
    case undo
    case redo
    case clearAllEdits
    case discardCapture
    case selectTool(EditorTool)
    case changeColor(RGBAColor)
    case copyColorHex(String)
    case resizeImage(CGSize)
    case toggleRecognizedText
    case showBackdrop
    case smartRedact
    case enhanceScreenshot
    case showShortcuts
}

@MainActor
protocol EditorToolbarControllerDelegate: AnyObject {
    func editorToolbar(_ toolbar: EditorToolbarController, perform command: EditorToolbarCommand)
}
