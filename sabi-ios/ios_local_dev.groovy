/**
 * Launcher for the shared IntelliJ run configuration
 * "iOS: SabiApp local Docker (Simulator)" (.run/iOS-SabiApp-local-Docker.xml).
 *
 * IntelliJ IDEA has no native "Shell Script" run-configuration type, so this
 * small Groovy launcher (bundled Groovy plugin) delegates to ios_local_dev.sh
 * — see DEVELOPERS_MANUAL.md, options 1.3/1.4.
 *
 * Working directory must be sabi-ios/ (as configured in the run configuration).
 * Env overrides SIM_UDID / SABI_BACKEND_URL / RESET are inherited from the
 * run configuration's environment.
 */
def dir = new File('.').canonicalFile

def script = new File(dir, 'ios_local_dev.sh')
if (!script.exists()) {
    System.err.println("✗ ${script.path} not found — check the working directory (expected: sabi-ios/)")
    System.exit(1)
}

println "→ ${script.path}"
def process = ['zsh', 'ios_local_dev.sh'].execute(null, dir)
process.consumeProcessOutput(System.out, System.err)
System.exit(process.waitForProcess())
