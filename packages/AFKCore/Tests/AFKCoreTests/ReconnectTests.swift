import XCTest
import LocalAuthentication
import NIOSSL
@testable import AFKCore

final class ReconnectTests: XCTestCase {
    func testTransientFailuresRetryButAPersonCancellingDoesNot() {
        XCTAssertTrue(SecurePhoneRelay.isRetryable(URLError(.timedOut)))
        XCTAssertTrue(SecurePhoneRelay.isRetryable(URLError(.networkConnectionLost)))
        XCTAssertTrue(SecurePhoneRelay.isRetryable(SecureError.disconnected))
        XCTAssertTrue(SecurePhoneRelay.isRetryable(LAError(.systemCancel)), "Face ID cancelled while the app came to the front")
        XCTAssertTrue(SecurePhoneRelay.isRetryable(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))), "Keychain still locked")
        XCTAssertFalse(SecurePhoneRelay.isRetryable(LAError(.userCancel)), "Never prompt again after the person said no")
        XCTAssertFalse(SecurePhoneRelay.isRetryable(SecureError.unauthorized))
        XCTAssertFalse(SecurePhoneRelay.isRetryable(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecItemNotFound))))
        XCTAssertLessThanOrEqual(SecurePhoneRelay.reconnectTimeout, .seconds(20))
    }
}
