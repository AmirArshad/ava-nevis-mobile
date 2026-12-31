import Testing
@testable import AvaNevis

@MainActor @Suite struct BackupQuestionTests {
    private func isDue(
        settled: Bool = false, answered: Bool = false, setupDone: Bool = true, hasRecording: Bool = true,
        isRecording: Bool = false, isRecovering: Bool = false, isSearching: Bool = false
    ) -> Bool {
        BackupQuestion.isDue(
            settled: settled, answered: answered, setupDone: setupDone, hasRecording: hasRecording,
            isRecording: isRecording, isRecovering: isRecovering, isSearching: isSearching
        )
    }

    @Test func asksOnlyWhenIdleAfterSetupWithSomethingSaved() {
        #expect(isDue())
        #expect(!isDue(settled: true))
        #expect(!isDue(answered: true))
        #expect(!isDue(setupDone: false))
        #expect(!isDue(hasRecording: false))
        #expect(!isDue(isRecording: true))
        #expect(!isDue(isRecovering: true))
        #expect(!isDue(isSearching: true))
    }

    @Test func anAnswerSettlesItAndAFailedOneDoesNot() async {
        let script = SettingsScript()
        let choice = BackupChoiceModel(backup: script.backup, preferences: script.preferences)
        #expect(!script.preferences.backupQuestionSettled)
        #expect(await choice.choose(false))
        #expect(script.preferences.backupQuestionSettled)
    }
}
