import AppKit

/// Shared Find behavior for the LilyPond and SuperCollider source editors.
@MainActor
class SourceTextView: NSTextView {
    override func performFindPanelAction(_ sender: Any?) {
        if let item = sender as? NSValidatedUserInterfaceItem,
           item.tag == Int(NSFindPanelAction.showFindPanel.rawValue),
           selectedRange().length > 0 {
            // Let AppKit copy the selection into its find state before the
            // bar opens and takes focus away from the source selection.
            let useSelection = NSMenuItem()
            useSelection.tag = Int(NSFindPanelAction.setFindString.rawValue)
            super.performFindPanelAction(useSelection)
        }
        super.performFindPanelAction(sender)
    }
}
