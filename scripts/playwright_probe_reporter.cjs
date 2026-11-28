'use strict';
// A list-only Playwright reporter owned by cf. The JSON reporter drops each
// project's `use` block, so it cannot say which browser a project drives. This
// reporter runs under `playwright test --list` and writes what the lane must
// know before any test runs: each project's browser and every selected test's
// project, absolute file and title path. It is public Reporter API only, so it
// works across Playwright versions. Output goes to the file named by
// CF_PROBE_OUT, never stdout, which a project's own code may also write to.
const fs = require('node:fs');

class CfProbeReporter {
  onBegin(config, suite) {
    const projects = config.projects.map((project) => ({
      name: project.name,
      browser: project.use.browserName || project.use.defaultBrowserType || 'chromium',
      testDir: project.testDir,
    }));
    const tests = suite.allTests().map((test) => ({
      project: test.parent.project() ? test.parent.project().name : '',
      file: test.location.file,
      titlePath: test.titlePath().slice(3),
    }));
    const out = {
      configFile: config.configFile || null,
      rootDir: config.rootDir,
      version: config.version,
      projects,
      tests,
    };
    fs.writeFileSync(process.env.CF_PROBE_OUT, JSON.stringify(out));
  }

  printsToStdio() {
    return false;
  }
}

module.exports = CfProbeReporter;
