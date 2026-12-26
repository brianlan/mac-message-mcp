import Testing
@testable import MessageMCPCore

@Suite("OTPFilter")
struct OTPFilterTests {
    @Test("Detects short-code and automated service senders")
    func shortCodeSendersDetected() {
        let shortCodes = [
            "10086",
            "95533",
            "12306",
            "22000",
            "445566",
            "10690123456789",
            "+861065795555",
            "955881234",
            "Google",
            "APPLE",
            "ALIPAY"
        ]
        for sender in shortCodes {
            #expect(OTPFilter.isShortCodeSender(sender), "Expected short code: \(sender)")
        }
    }

    @Test("Does not block normal phones, emails, or group chat identifiers")
    func normalSendersNotBlocked() {
        let normal = [
            "+8613800138000",
            "13912345678",
            "+14155551234",
            "alice@icloud.com",
            "bob.smith@example.com",
            "chat123456789012345678"
        ]
        for sender in normal {
            #expect(!OTPFilter.isShortCodeSender(sender), "Should not flag normal sender: \(sender)")
        }
    }

    @Test("Detects Chinese and English OTP / verification messages")
    func chineseAndEnglishOTPContentDetected() {
        let otps = [
            "【某某平台】您的验证码是 482910，5分钟内有效，请勿泄露。",
            "您的登录校验码：8392",
            "动态密码 123456，切勿泄露给他人",
            "Your verification code is 619204. Do not share it.",
            "G-918273 is your Google verification code.",
            "Your Apple Account Code is: 441-902",
            "Use OTP 778899 to complete sign in.",
            "Security code: A7K9M2"
        ]
        for msg in otps {
            #expect(OTPFilter.isOTPContent(msg), "Expected OTP detection for: \(msg)")
        }
    }

    @Test("Does not falsely block normal messages or package pickup codes")
    func normalConversationNotBlockedAsOTP() {
        let normal = [
            "明天下午 1430 在公司楼下碰面",
            "快递已到丰巢柜，取件码 882910，请及时领取",
            "I bought a new laptop for 1999 dollars",
            "今天项目进度不错，晚上开会同步一下",
            "Room number is 4021, call me when you arrive"
        ]
        for msg in normal {
            #expect(!OTPFilter.isOTPContent(msg), "False positive OTP on: \(msg)")
        }
    }
}
