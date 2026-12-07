import XCTest
@testable import ScrollStitchCore

final class OperatorFixtureContextTests:XCTestCase {
    private func preferences() -> UserDefaults {
        let suite="ScrollStitch.fixture-test."+UUID().uuidString
        let preferences=UserDefaults(suiteName:suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName:suite) }
        return preferences
    }
    func testExplicitFixtureSurvivesLaunchWithoutDeveloperArguments() {
        let prefs=preferences()
        XCTAssertNil(OperatorFixtureContext.resolve(arguments:[],preferences:prefs))
        XCTAssertEqual(OperatorFixtureContext.resolve(arguments:["--m1-fixture","unknown"],preferences:prefs),"unknown")
        // Settings can kill the process and relaunch without its previous launch arguments.
        XCTAssertEqual(OperatorFixtureContext.resolve(arguments:[],preferences:prefs),"unknown")
        XCTAssertEqual(OperatorFixtureContext.resolve(arguments:["--m1-fixture","blank"],preferences:prefs),"blank")
        XCTAssertEqual(OperatorFixtureContext.resolve(arguments:[],preferences:prefs),"blank")
    }
    func testExplicitExitPreservesUnrelatedPreferencesAndSurvivesRestart() {
        let prefs=preferences();prefs.set("keep",forKey:"unrelatedPreference")
        _=OperatorFixtureContext.resolve(arguments:["--m1-fixture","unknown"],preferences:prefs)
        XCTAssertNil(OperatorFixtureContext.resolve(arguments:["--m1-production"],preferences:prefs))
        XCTAssertNil(OperatorFixtureContext.resolve(arguments:[],preferences:prefs))
        XCTAssertEqual(prefs.string(forKey:"unrelatedPreference"),"keep")
    }
    func testInvalidFixtureCannotEscapeItsStoreOrDiscardAnActiveFixture() {
        let prefs=preferences()
        XCTAssertNil(OperatorFixtureContext.resolve(arguments:["--m1-fixture","../../ScrollStitch"],preferences:prefs))
        _=OperatorFixtureContext.resolve(arguments:["--m1-fixture","collage"],preferences:prefs)
        XCTAssertEqual(OperatorFixtureContext.resolve(arguments:["--m1-fixture","../../ScrollStitch"],preferences:prefs),"collage")
        XCTAssertNil(OperatorFixtureContext.resolve(arguments:["--m1-production","--m1-fixture","unknown"],preferences:prefs))
    }
}
