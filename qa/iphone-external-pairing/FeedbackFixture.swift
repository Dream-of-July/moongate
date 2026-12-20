/// No import, invitation, device, network or AppModel construction.
/// Compile with the production ExternalFirstPairingFeedback.swift only.
@main
struct FeedbackFixture {
    static func main() {
        var feedback = ExternalFirstPairingFeedback()
        let expired = "二维码过期了，请在 Mac 上重新生成"
        let unreachable = "连不上 Mac，请确认 Mac 开着、月之门在运行"

        feedback.show(classified: expired)
        precondition(feedback.homeNotice == nil && feedback.welcomeNotice == nil)
        feedback.setWelcomeVisible(true)
        let first = feedback.welcomeNotice!
        precondition(first.message == expired && feedback.homeNotice == nil && feedback.inlineMessage == nil)
        precondition(!feedback.claimOutsideFocus(id: first.id, onWelcome: false))
        precondition(feedback.claimOutsideFocus(id: first.id, onWelcome: true))
        precondition(!feedback.claimOutsideFocus(id: first.id, onWelcome: true))
        feedback.setWelcomeVisible(false)
        // Closing Welcome without acknowledging doesn't manufacture a
        // second error or consume one the user may not have read.
        precondition(feedback.homeNotice == first && feedback.welcomeNotice == nil)
        precondition(!feedback.claimOutsideFocus(id: first.id, onWelcome: false))
        feedback.dismissOutside(id: first.id)
        precondition(feedback.homeNotice == nil)

        feedback.show(classified: unreachable)
        let second = feedback.homeNotice!
        precondition(second.message == unreachable && feedback.welcomeNotice == nil && feedback.inlineMessage == nil)
        feedback.clear() // explicit new attempt
        precondition(feedback.homeNotice == nil)
        feedback.show(classified: unreachable)
        let third = feedback.homeNotice!
        precondition(third.id != second.id) // same classification, genuinely new attempt
        feedback.dismissOutside(id: second.id)
        precondition(feedback.homeNotice == third) // stale dismissal cannot consume it
        precondition(feedback.claimOutsideFocus(id: third.id, onWelcome: false))

        feedback.setInlineVisible(true)
        precondition(feedback.homeNotice == nil && feedback.inlineMessage == nil)
        feedback.show(classified: expired)
        precondition(feedback.inlineMessage == expired && feedback.homeNotice == nil && feedback.welcomeNotice == nil)
        feedback.dismissOutside(id: third.id)
        precondition(feedback.inlineMessage == expired)
        feedback.setInlineVisible(false)
        precondition(feedback.homeNotice == nil && feedback.inlineMessage == nil)

        var lateInWelcome = ExternalFirstPairingFeedback()
        lateInWelcome.setWelcomeVisible(true)
        lateInWelcome.show(classified: expired)
        let oldWelcomeNotice = lateInWelcome.welcomeNotice!
        precondition(lateInWelcome.claimOutsideFocus(id: oldWelcomeNotice.id, onWelcome: true))
        lateInWelcome.clear()
        lateInWelcome.show(classified: unreachable) // replacement arrived but its view did not appear
        lateInWelcome.setWelcomeVisible(false)
        lateInWelcome.dismissOutside(id: oldWelcomeNotice.id)
        precondition(lateInWelcome.homeNotice?.message == unreachable)

        var afterWelcome = ExternalFirstPairingFeedback()
        afterWelcome.setWelcomeVisible(true)
        afterWelcome.setWelcomeVisible(false) // no failure had arrived while the sheet existed
        afterWelcome.show(classified: expired)
        precondition(afterWelcome.homeNotice?.message == expired && afterWelcome.welcomeNotice == nil)
        var parked = ExternalFirstPairingFeedback()
        parked.setWelcomeVisible(true)
        parked.show(classified: expired)
        let parkedNotice = parked.welcomeNotice!
        precondition(parked.claimOutsideFocus(id: parkedNotice.id, onWelcome: true))
        parked.setInlineVisible(true)
        parked.setInlineVisible(true)
        parked.setWelcomeVisible(false) // Back will now go to the ordinary tabs.
        precondition(parked.homeNotice == nil && parked.welcomeNotice == nil && parked.inlineMessage == nil)
        precondition(!parked.claimOutsideFocus(id: parkedNotice.id, onWelcome: false))
        parked.dismissOutside(id: parkedNotice.id) // A stale surface cannot dismiss while Settings owns the screen.
        parked.setInlineVisible(false)
        parked.setInlineVisible(false)
        precondition(parked.homeNotice == parkedNotice && parked.inlineMessage == nil)
        precondition(!parked.claimOutsideFocus(id: parkedNotice.id, onWelcome: false))
        parked.dismissOutside(id: parkedNotice.id)
        parked.setInlineVisible(true)
        parked.setInlineVisible(false)
        precondition(parked.homeNotice == nil)

        var unseen = ExternalFirstPairingFeedback()
        unseen.setWelcomeVisible(false)
        unseen.show(classified: unreachable)
        let firstUnseen = unseen.homeNotice!
        unseen.setInlineVisible(true)
        unseen.setInlineVisible(false)
        precondition(unseen.homeNotice == firstUnseen)
        precondition(unseen.claimOutsideFocus(id: firstUnseen.id, onWelcome: false))
        precondition(!unseen.claimOutsideFocus(id: firstUnseen.id, onWelcome: false))

        unseen.setInlineVisible(true)
        unseen.clear() // An accepted new attempt retires the parked notice.
        unseen.show(classified: expired)
        precondition(unseen.inlineMessage == expired && unseen.homeNotice == nil)
        unseen.setInlineVisible(false)
        precondition(unseen.homeNotice == nil && unseen.inlineMessage == nil)
        unseen.setInlineVisible(true)
        precondition(unseen.inlineMessage == nil)
        unseen.setInlineVisible(false)
        unseen.show(classified: unreachable)
        let newOutside = unseen.homeNotice!
        precondition(newOutside.id != firstUnseen.id && newOutside.message == firstUnseen.message)
        unseen.dismissOutside(id: firstUnseen.id)
        precondition(unseen.homeNotice == newOutside)
        precondition(unseen.claimOutsideFocus(id: newOutside.id, onWelcome: false))
        print("External first-pair feedback fixture passed")
    }
}
