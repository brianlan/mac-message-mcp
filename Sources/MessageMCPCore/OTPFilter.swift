import Foundation

/// Layer-2 privacy filter that suppresses short-code SMS senders and one-time verification codes.
public enum OTPFilter {
    /// Strong Chinese OTP phrases that almost exclusively indicate authentication/verification codes.
    private static let strongChineseOTPKeywords: [String] = [
        "验证码",
        "校验码",
        "动态码",
        "动态密码",
        "一次性密码",
        "口令码",
        "登录码",
        "确认码",
        "短信密码"
    ]

    /// Secondary Chinese keywords that indicate OTP when accompanied by a 4-8 digit code.
    private static let weakChineseOTPKeywords: [String] = [
        "安全码",
        "随机码",
        "授权码",
        "验证代码",
        "切勿泄露",
        "请勿泄露",
        "请勿告知他人",
        "不要告诉他人"
    ]

    /// English OTP phrases (matched case-insensitively).
    private static let englishOTPKeywords: [String] = [
        "verification code",
        "security code",
        "one-time password",
        "one time password",
        "one-time code",
        "one time code",
        "one-time passcode",
        "one time passcode",
        "passcode",
        "login code",
        "sign-in code",
        "sign in code",
        "signin code",
        "2fa code",
        "mfa code",
        "auth code",
        "authentication code",
        "confirmation code",
        "verify your",
        "apple account code",
        "apple id code",
        "otp"
    ]

    /// Matches 4-8 digit codes, grouped codes like `123-456` / `123 456`, or Google-style `G-123456`.
    private static let codeTokenRegex = try! NSRegularExpression(
        pattern: #"(?:(?<![A-Za-z0-9])(?:[A-Z]-)?\d{4,8}(?![A-Za-z0-9])|(?<!\d)\d{3}[-\s]\d{3}(?!\d))"#
    )

    /// Matches alphanumeric OTP codes right after a colon/is (e.g. `code: A7K9M2`).
    private static let explicitAlphaNumCodeRegex = try! NSRegularExpression(
        pattern: #"(?:code|otp|passcode|验证码|校验码)\s*(?:is|为|：|:)?\s*[A-Z0-9]{4,8}\b"#,
        options: [.caseInsensitive]
    )

    /// Returns true if a sender handle / 1:1 chat identifier looks like an automated SMS short code
    /// or service number (e.g. `1069...`, `95533`, `10086`, `22000`, `Google`, `APPLE`).
    ///
    /// Note: Never flags group chat identifiers (`chat123456...`) or email addresses (`user@example.com`).
    public static func isShortCodeSender(_ identifier: String) -> Bool {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // Email / Apple ID handles are normal accounts, not SMS short codes.
        if trimmed.contains("@") {
            return false
        }

        // Apple Messages group chat identifiers always start with `chat` + digits.
        if isGroupChatIdentifier(trimmed) {
            return false
        }

        // Alphanumeric SMS sender IDs (e.g. "APPLE", "Google", "ALIPAY", "Verify")
        let hasLetter = trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }
        if hasLetter {
            return true
        }

        // Extract digits from phone/short-code string
        let digits = trimmed.filter(\.isNumber)
        guard !digits.isEmpty else { return false }

        // Standard short codes: 3 to 6 digits (e.g., 10086, 95533, 22000, 12306, 445566)
        if digits.count >= 3 && digits.count <= 6 {
            return true
        }

        // Strip China country code if present for Chinese service number prefix detection
        let cnLocal: String
        if digits.hasPrefix("86") && digits.count >= 7 {
            cnLocal = String(digits.dropFirst(2))
        } else {
            cnLocal = digits
        }

        // Chinese SMS gateway / SP short codes (106x..., e.g. 1065, 1068, 1069)
        if cnLocal.hasPrefix("106") && cnLocal.count >= 5 {
            return true
        }

        // Chinese 95xxx / 96xxx bank/enterprise service numbers (including sub-extensions up to 16 digits)
        if (cnLocal.hasPrefix("95") || cnLocal.hasPrefix("96")) && cnLocal.count >= 5 && cnLocal.count != 11 {
            return true
        }

        // Chinese carrier / public hotlines with sub-extensions (e.g. 10086xxxx, 10010xxxx, 10000xxxx, 12306xxx)
        if (cnLocal.hasPrefix("10086") || cnLocal.hasPrefix("10010") || cnLocal.hasPrefix("10000") || cnLocal.hasPrefix("12306")) {
            return true
        }

        return false
    }

    /// Returns true if the decoded message text appears to contain a verification code / OTP.
    public static func isOTPContent(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        for keyword in strongChineseOTPKeywords {
            if trimmed.contains(keyword) {
                return true
            }
        }

        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let hasNumericCode = codeTokenRegex.firstMatch(in: trimmed, range: range) != nil

        if hasNumericCode {
            for keyword in weakChineseOTPKeywords {
                if trimmed.contains(keyword) {
                    return true
                }
            }
        }

        let lower = trimmed.lowercased()
        let hasEnglishKeyword = englishOTPKeywords.contains { keyword in
            if keyword == "otp" {
                // Match `otp` as a whole word to avoid matching words like "laptop" or "photo".
                return lower.range(of: #"\botp\b"#, options: .regularExpression) != nil
            }
            return lower.contains(keyword)
        }

        if hasEnglishKeyword {
            if hasNumericCode {
                return true
            }
            if explicitAlphaNumCodeRegex.firstMatch(in: trimmed, range: range) != nil {
                return true
            }
        }

        // Special pattern: Google verification SMS `G-123456 is your Google verification code.`
        if trimmed.range(of: #"(?<![A-Za-z0-9])G-\d{6}(?![A-Za-z0-9])"#, options: .regularExpression) != nil {
            return true
        }

        return false
    }

    public static func shouldFilterMessage(
        text: String,
        senderIdentifier: String?,
        chatIdentifier: String,
        isGroupChat: Bool,
        isFromMe: Bool,
        policy: Policy
    ) -> Bool {
        if policy.filterShortCodes && !isFromMe {
            if let sender = senderIdentifier,
               !policy.isExplicitlyAllowedSender(sender),
               isShortCodeSender(sender) {
                return true
            }
            if !isGroupChat,
               !policy.isExplicitlyAllowedSender(chatIdentifier),
               isShortCodeSender(chatIdentifier) {
                return true
            }
        }

        if policy.filterOTP && isOTPContent(text) {
            return true
        }

        return false
    }

    public static func isGroupChatIdentifier(_ identifier: String) -> Bool {
        guard identifier.hasPrefix("chat"), identifier.count > 4 else { return false }
        let suffix = identifier.dropFirst(4)
        return suffix.allSatisfy(\.isNumber)
    }
}
