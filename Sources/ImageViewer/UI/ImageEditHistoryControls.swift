import SwiftUI

struct ImageEditHistoryControls: View {
  @ObservedObject var store: AppStore
  var body: some View {
    HStack(spacing: 12) {
      Button(action: store.undoImageEdit) {
        Label(L10n.text("edited.undo"), systemImage: "arrow.uturn.backward")
      }.disabled(!store.canUndoImageEdit).viewerHelp(L10n.text("edited.undo"))
        .accessibilityIdentifier("editor.undo")
      Button(action: store.redoImageEdit) {
        Label(L10n.text("다시 실행"), systemImage: "arrow.uturn.forward")
      }.disabled(!store.canRedoImageEdit).viewerHelp(L10n.text("다시 실행"))
        .accessibilityIdentifier("editor.redo")
    }.labelStyle(.iconOnly).buttonStyle(.bordered).controlSize(.small)
  }
}

struct UnsavedImageEditsSheet: View {
  let request: UnsavedImageEdits
  let choose: (UnsavedEditDecision) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(L10n.text("edited.unsaved.title")).font(.headline)
      Text(verbatim: request.asset.filename).lineLimit(2).truncationMode(.middle)
      Text(L10n.text("edited.unsaved.message")).fixedSize(horizontal: false, vertical: true)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) { buttons }
        VStack(alignment: .trailing, spacing: 10) { buttons }
      }.frame(maxWidth: .infinity, alignment: .trailing)
    }.padding(24).frame(minWidth: 380, idealWidth: 480, maxWidth: 540)
  }

  @ViewBuilder private var buttons: some View {
    Button(L10n.text("취소")) { choose(.cancel) }.keyboardShortcut(.cancelAction)
    Button(L10n.text("edited.unsaved.discard")) { choose(.discard) }
    Button(L10n.text("저장")) { choose(.save) }.keyboardShortcut(.defaultAction)
  }
}
