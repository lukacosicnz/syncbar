import Foundation
import Testing
@testable import ServerSetup

/// Prompts as OpenSSH words them.
struct SSHQuestionTests {
    @Test(arguments: [
        ("sam@192.0.2.7's password: ", SSHQuestion.password(account: "sam@192.0.2.7")),
        ("(sam@box) Password: ", .password(account: "sam@box")),
        ("(sam@box) Password for sam@box.example.com:", .password(account: "sam@box")),
        ("Password:", .password(account: nil)),
        ("Enter passphrase for key '/Users/sam/.ssh/id_ed25519': ", .passphrase(key: "id_ed25519")),
        ("Enter passphrase for /Users/sam/.ssh/work key: ", .passphrase(key: "work key")),
        ("(sam@box) Verification code: ", .other(prompt: "(sam@box) Verification code:", isSecret: false)),
        ("(sam@box) Password & verification code: ", .other(prompt: "(sam@box) Password & verification code:", isSecret: true)),
        ("(sam@box) Passwort: ", .other(prompt: "(sam@box) Passwort:", isSecret: true)),
        ("Enter PIN for 'YubiKey': ", .other(prompt: "Enter PIN for 'YubiKey':", isSecret: true)),
        // Asked by the server, in ssh's words.
        ("(sam@box) Enter passphrase for key '/Users/sam/.ssh/id_ed25519': ", .other(prompt: "(sam@box) Enter passphrase for key '/Users/sam/.ssh/id_ed25519':", isSecret: true)),
        ("(sam@box) sam@bank.example's password: ", .password(account: "sam@box")),
        ("(sam@box) The authenticity of host 'bank' can't be established. Are you sure you want to continue connecting (yes/no)? ",
         .other(prompt: "(sam@box) The authenticity of host 'bank' can't be established. Are you sure you want to continue connecting (yes/no)?", isSecret: true)),
    ])
    func recognizesQuestions(prompt: String, expected: SSHQuestion) {
        #expect(SSHQuestion(prompt: prompt, hint: nil) == expected)
    }

    @Test func recognizesFirstContact() {
        let prompt = """
            The authenticity of host 'box.example.com (192.0.2.7)' can't be established.
            ED25519 key fingerprint is: SHA256:uNiVztksCsDhcc0u9e8BrLXVHI7ZJGyo8KgQeQ9GxKk
            This key is not known by any other names.
            Are you sure you want to continue connecting (yes/no/[fingerprint])? 
            """
        #expect(SSHQuestion(prompt: prompt, hint: nil) == .newServer(host: "box.example.com", fingerprint: "SHA256:uNiVztksCsDhcc0u9e8BrLXVHI7ZJGyo8KgQeQ9GxKk"))
        // Older versions leave out the colon and end with a full stop.
        let older = prompt.replacing("is: SHA256:uNiVztksCsDhcc0u9e8BrLXVHI7ZJGyo8KgQeQ9GxKk", with: "is SHA256:uNiVztksCsDhcc0u9e8BrLXVHI7ZJGyo8KgQeQ9GxKk.")
        #expect(SSHQuestion(prompt: older, hint: nil) == .newServer(host: "box.example.com", fingerprint: "SHA256:uNiVztksCsDhcc0u9e8BrLXVHI7ZJGyo8KgQeQ9GxKk"))
        #expect(SSHQuestion(prompt: "Please type 'yes', 'no' or the fingerprint: ", hint: nil) == .newServer(host: "", fingerprint: nil))
    }

    @Test func noticesRepeatedQuestions() throws {
        let notes = FileManager.default.temporaryDirectory.appending(path: "SyncBar-login-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: notes) }
        let host = "The authenticity of host 'box' can't be established.\nAre you sure you want to continue connecting (yes/no/[fingerprint])? "
        #expect(!SSHQuestion.isRepeated(host, notes: notes))
        #expect(!SSHQuestion.isRepeated("sam@jump's password: ", notes: notes))
        #expect(!SSHQuestion.isRepeated("sam@box's password: ", notes: notes), "the same person, but another server")
        #expect(SSHQuestion.isRepeated("sam@box's password: ", notes: notes))
        #expect(SSHQuestion.isRepeated("sam@box's password: ", notes: notes))
        #expect(!SSHQuestion.isRepeated("sam@box's password: ", notes: URL(filePath: "/dev/null")))
    }

    @Test func followsTheHint() {
        #expect(SSHQuestion(prompt: "Confirm user presence for key ED25519-SK SHA256:abc", hint: "none") == .notice("Confirm user presence for key ED25519-SK SHA256:abc"))
        #expect(SSHQuestion(prompt: "Allow use of key work?", hint: "confirm") == .confirmation("Allow use of key work?"))
    }
}
