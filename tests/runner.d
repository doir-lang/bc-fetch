module runner;

version (Windows)
	private alias modules = imported!"std.meta".AliasSeq!(
		"bc.json",
		"bc.json.parser",
		"bc.json.edit",
		"bc.jsonrpc",
		"bc.http.message",
		"bc.http.headers",
		"bc.http.windows",
		"bc.http",
	);
else
	private alias modules = imported!"std.meta".AliasSeq!(
		"bc.json",
		"bc.json.parser",
		"bc.json.edit",
		"bc.jsonrpc",
		"bc.http.message",
		"bc.http.headers",
		"bc.http",
	);

private int runEveryTest() {
	cast(void) imported!"fp.testing".runTests!modules("bc-fetch");
	return 0;
}

version(BchCoverage) {
	shared static this() {
		static import core.runtime;
		core.runtime.Runtime.extendedModuleUnitTester = () => core.runtime.UnitTestResult(0, 0, true, false);
	}

	int main() { return runEveryTest(); }
} else
	extern(C) int main() { return runEveryTest(); }
