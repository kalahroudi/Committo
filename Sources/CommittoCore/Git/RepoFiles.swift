import Foundation

/// A project's main language, picked from the files already in the folder (or chosen in the wizard).
public enum ProjectStack: String, CaseIterable, Sendable, Codable {
    case swift, node, python, rust, go, java, other
    public var label: String {
        switch self { case .swift: "Swift"; case .node: "Node / TypeScript"; case .python: "Python"; case .rust: "Rust"; case .go: "Go"; case .java: "Java / Kotlin"; case .other: "Other" }
    }
    /// Looks at top-level marker files only (cheap; no tree walk).
    public static func detect(in dir: URL) -> ProjectStack {
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        if names.contains("Package.swift") || names.contains(where: { $0.hasSuffix(".xcodeproj") }) { return .swift }
        if names.contains("package.json") { return .node }
        if names.contains("Cargo.toml") { return .rust }
        if names.contains("go.mod") { return .go }
        if names.contains("pyproject.toml") || names.contains("requirements.txt") || names.contains("setup.py") { return .python }
        if names.contains("pom.xml") || names.contains("build.gradle") || names.contains("build.gradle.kts") { return .java }
        return .other
    }
}

public enum RepoVisibility: String, CaseIterable, Sendable, Codable {
    case `private`, `internal`, `public`
    public var label: String { switch self { case .private: "Private"; case .internal: "Internal"; case .public: "Public" } }
}

// MARK: Licenses

public struct LicenseChoice: Identifiable, Hashable, Sendable {
    public var id: String { spdx }
    public let spdx: String, name: String
    /// False when only a short notice is written and the full legal text must be added from `url`.
    public let fullText: Bool
    public let url: String
}

public enum LicenseCatalog {
    public static let all: [LicenseChoice] = [
        .init(spdx: "MIT", name: "MIT License", fullText: true, url: "https://spdx.org/licenses/MIT.html"),
        .init(spdx: "Apache-2.0", name: "Apache License 2.0", fullText: false, url: "https://www.apache.org/licenses/LICENSE-2.0.txt"),
        .init(spdx: "BSD-2-Clause", name: "BSD 2-Clause", fullText: true, url: "https://spdx.org/licenses/BSD-2-Clause.html"),
        .init(spdx: "BSD-3-Clause", name: "BSD 3-Clause", fullText: true, url: "https://spdx.org/licenses/BSD-3-Clause.html"),
        .init(spdx: "ISC", name: "ISC License", fullText: true, url: "https://spdx.org/licenses/ISC.html"),
        .init(spdx: "MPL-2.0", name: "Mozilla Public License 2.0", fullText: false, url: "https://www.mozilla.org/media/MPL/2.0/index.txt"),
        .init(spdx: "GPL-3.0-only", name: "GNU GPL v3", fullText: false, url: "https://www.gnu.org/licenses/gpl-3.0.txt"),
        .init(spdx: "AGPL-3.0-only", name: "GNU AGPL v3", fullText: false, url: "https://www.gnu.org/licenses/agpl-3.0.txt"),
        .init(spdx: "LGPL-3.0-only", name: "GNU LGPL v3", fullText: false, url: "https://www.gnu.org/licenses/lgpl-3.0.txt"),
        .init(spdx: "Unlicense", name: "The Unlicense", fullText: true, url: "https://unlicense.org/"),
        .init(spdx: "CC0-1.0", name: "CC0 1.0 (public domain)", fullText: false, url: "https://creativecommons.org/publicdomain/zero/1.0/legalcode.txt"),
    ]
    public static func choice(_ spdx: String) -> LicenseChoice? { all.first { $0.spdx == spdx } }

    /// The default for a new repository: no licence file for private code (all rights reserved), Apache-2.0 for
    /// Swift, Rust and Java projects (patent grant is the convention there), MIT otherwise.
    public static func suggest(visibility: RepoVisibility, stack: ProjectStack) -> String? {
        guard visibility == .public else { return nil }
        switch stack { case .swift, .rust, .java: return "Apache-2.0"; default: return "MIT" }
    }

    public static func text(_ spdx: String, holder: String, year: Int) -> String? {
        guard let c = choice(spdx) else { return nil }
        let copyright = "Copyright (c) \(year) \(holder)"
        switch spdx {
        case "MIT":
            return """
            MIT License

            \(copyright)

            Permission is hereby granted, free of charge, to any person obtaining a copy
            of this software and associated documentation files (the "Software"), to deal
            in the Software without restriction, including without limitation the rights
            to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
            copies of the Software, and to permit persons to whom the Software is
            furnished to do so, subject to the following conditions:

            The above copyright notice and this permission notice shall be included in all
            copies or substantial portions of the Software.

            THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
            IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
            FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
            AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
            LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
            OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
            SOFTWARE.

            """
        case "ISC":
            return """
            ISC License

            \(copyright)

            Permission to use, copy, modify, and/or distribute this software for any
            purpose with or without fee is hereby granted, provided that the above
            copyright notice and this permission notice appear in all copies.

            THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH
            REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY
            AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT,
            INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM
            LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR
            OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR
            PERFORMANCE OF THIS SOFTWARE.

            """
        case "BSD-2-Clause", "BSD-3-Clause":
            let three = spdx == "BSD-3-Clause"
            return """
            \(c.name) License

            \(copyright)

            Redistribution and use in source and binary forms, with or without
            modification, are permitted provided that the following conditions are met:

            1. Redistributions of source code must retain the above copyright notice, this
               list of conditions and the following disclaimer.

            2. Redistributions in binary form must reproduce the above copyright notice,
               this list of conditions and the following disclaimer in the documentation
               and/or other materials provided with the distribution.
            \(three ? "\n3. Neither the name of the copyright holder nor the names of its\n   contributors may be used to endorse or promote products derived from\n   this software without specific prior written permission.\n" : "")
            THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
            AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
            IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
            DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
            FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
            DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
            SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
            CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
            OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
            OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

            """
        case "Unlicense":
            return """
            This is free and unencumbered software released into the public domain.

            Anyone is free to copy, modify, publish, use, compile, sell, or distribute this
            software, either in source code form or as a compiled binary, for any purpose,
            commercial or non-commercial, and by any means.

            In jurisdictions that recognize copyright laws, the author or authors of this
            software dedicate any and all copyright interest in the software to the public
            domain. We make this dedication for the benefit of the public at large and to
            the detriment of our heirs and successors. We intend this dedication to be an
            overt act of relinquishment in perpetuity of all present and future rights to
            this software under copyright law.

            THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
            IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
            FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
            AUTHORS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN
            ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
            WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

            For more information, please refer to <https://unlicense.org>

            """
        default:
            // The long licences are not bundled: a notice that names the SPDX id and links to the canonical text.
            return """
            \(c.name) (SPDX: \(spdx))

            \(copyright)

            This project is licensed under the \(c.name). The full licence text is at:
            \(c.url)

            Replace this notice with the full text before publishing.

            """
        }
    }
}

// MARK: .gitignore, README, CI and the other generated files

public enum RepoTemplates {
    /// Stack-specific ignore patterns, one per line. The scan's suggestions (from the real folder) are added by the caller.
    public static func ignores(for stack: ProjectStack) -> [String] {
        let common = [".DS_Store", ".idea/", ".vscode/", "*.log"]
        let own: [String]
        switch stack {
        case .swift: own = [".build/", "*.xcodeproj/xcuserdata/", "xcuserdata/", "DerivedData/", ".swiftpm/"]
        case .node: own = ["node_modules/", "dist/", "coverage/", ".env", ".next/"]
        case .python: own = ["__pycache__/", "*.pyc", ".venv/", "venv/", ".pytest_cache/", "*.egg-info/", ".env"]
        case .rust: own = ["target/"]
        case .go: own = ["bin/", "vendor/", "*.test", "*.out"]
        case .java: own = ["build/", "target/", ".gradle/", "*.class", "out/"]
        case .other: own = []
        }
        return common + own
    }

    public static func readme(name: String, description: String, stack: ProjectStack, license: String?) -> String {
        var s = "# \(name)\n\n"
        if !description.isEmpty { s += description + "\n\n" }
        let (build, test): (String, String)
        switch stack {
        case .swift: (build, test) = ("swift build", "swift test")
        case .node: (build, test) = ("npm install", "npm test")
        case .python: (build, test) = ("pip install -e .", "pytest")
        case .rust: (build, test) = ("cargo build", "cargo test")
        case .go: (build, test) = ("go build ./...", "go test ./...")
        case .java: (build, test) = ("./gradlew build", "./gradlew test")
        case .other: (build, test) = ("", "")
        }
        if !build.isEmpty { s += "## Build and test\n\n```sh\n\(build)\n\(test)\n```\n\n" }
        if let license { s += "## License\n\n\(LicenseCatalog.choice(license)?.name ?? license). See [LICENSE](LICENSE).\n" }
        return s
    }

    public struct Workflow: Equatable, Sendable {
        public let path: String
        public let contents: String
        /// Job names the provider will report as checks; they fill the ruleset's required status checks.
        public let checkNames: [String]
    }

    /// A one-job build-and-test workflow for the provider. Nil for providers without a CI file format here.
    /// A project with no sources yet passes and says so; once there are sources they are really built and tested.
    public static func starterCI(stack: ProjectStack, provider: ProviderKind, branch: String) -> Workflow? {
        let script = ciScript(stack)
        func block(_ indent: Int) -> String { script.map { String(repeating: " ", count: indent) + $0 }.joined(separator: "\n") + "\n" }
        switch provider {
        case .github:
            let runs = stack == .swift ? "macos-15" : "ubuntu-latest"
            let steps = (["- uses: actions/checkout@v4"] + ciSetup(stack)).map { "      " + $0 }.joined(separator: "\n")
            let yml = "name: CI\non:\n  push:\n    branches: [\(branch)]\n  pull_request:\njobs:\n  build:\n    runs-on: \(runs)\n    steps:\n"
                + steps + "\n      - name: Build and test\n        run: |\n" + block(10)
            return Workflow(path: ".github/workflows/ci.yml", contents: yml, checkNames: ["build"])
        case .gitlab:
            let image = stack == .node ? "node:22" : stack == .python ? "python:3.12" : stack == .rust ? "rust:latest" : stack == .go ? "golang:1.23" : stack == .swift ? "swift:6.0" : stack == .java ? "gradle:8-jdk21" : "alpine:3"
            let yml = "build:\n  image: \(image)\n  script:\n    - |\n" + block(6)
            return Workflow(path: ".gitlab-ci.yml", contents: yml, checkNames: ["build"])
        case .bitbucket:
            let yml = "pipelines:\n  default:\n    - step:\n        name: build\n        script:\n          - |\n" + block(12)
            return Workflow(path: "bitbucket-pipelines.yml", contents: yml, checkNames: ["build"])
        default: return nil
        }
    }

    private static func ciSetup(_ s: ProjectStack) -> [String] {
        switch s {
        case .node: ["- uses: actions/setup-node@v4", "  with: { node-version: 22 }"]
        case .python: ["- uses: actions/setup-python@v5", "  with: { python-version: \"3.12\" }"]
        case .go: ["- uses: actions/setup-go@v5", "  with: { go-version: stable }"]
        case .swift, .rust, .java, .other: []
        }
    }

    /// The shell lines every provider runs.
    static func ciScript(_ s: ProjectStack) -> [String] {
        /// Skips only while there is not a single source or manifest; a half-set-up project still fails.
        func guarded(_ language: String, _ names: [String], _ run: [String]) -> [String] {
            let match = names.map { "-name '\($0)'" }.joined(separator: " -o ")
            return ["if [ -z \"$(find . -type f \\( \(match) \\) -not -path './.git/*' -not -path './node_modules/*' -not -path './.build/*' | head -n 1)\" ]; then",
                    "  echo \"No \(language) sources yet: nothing to build or test.\"",
                    "else"] + run.map { "  " + $0 } + ["fi"]
        }
        switch s {
        case .swift: return guarded("Swift", ["*.swift"], ["swift build", "swift test"])
        case .node:
            return guarded("JavaScript or TypeScript", ["package.json", "*.js", "*.mjs", "*.cjs", "*.jsx", "*.ts", "*.tsx"],
                           ["if [ -f package-lock.json ]; then npm ci; else npm install; fi", "npm test --if-present"])
        case .python:
            // pytest exits 5 when there are no tests; every other failure stays a failure.
            return guarded("Python", ["*.py", "pyproject.toml", "requirements.txt"],
                           ["if [ -f pyproject.toml ] || [ -f setup.py ]; then pip install -e .; fi",
                            "if [ -f requirements.txt ]; then pip install -r requirements.txt; fi",
                            "pip install pytest",
                            "pytest || { code=$?; [ \"$code\" -eq 5 ] || exit \"$code\"; echo \"No tests yet.\"; }"])
        case .rust: return guarded("Rust", ["*.rs", "Cargo.toml"], ["cargo build", "cargo test"])
        case .go: return guarded("Go", ["*.go", "go.mod"], ["go build ./...", "go test ./..."])
        case .java:
            return guarded("Java or Kotlin", ["*.java", "*.kt", "pom.xml", "build.gradle", "build.gradle.kts"],
                           ["if [ -x ./gradlew ]; then ./gradlew build; elif [ -f pom.xml ]; then mvn -B verify; else gradle build; fi"])
        case .other: return ["echo \"add your build and test commands\""]
        }
    }

    public static func contributing(name: String, branch: String) -> String {
        "# Contributing to \(name)\n\n1. Branch from `\(branch)`.\n2. Keep changes focused; add or update tests.\n3. Open a pull request. CI must pass before it can be merged.\n"
    }
    public static func security(name: String) -> String {
        "# Security policy\n\nPlease report vulnerabilities privately to the maintainers of \(name) instead of opening a public issue. Include steps to reproduce and the affected version.\n"
    }
    public static func codeowners(owner: String) -> String { "* @\(owner)\n" }
    public static let editorconfig = "root = true\n\n[*]\nindent_style = space\nindent_size = 4\nend_of_line = lf\ncharset = utf-8\ntrim_trailing_whitespace = true\ninsert_final_newline = true\n"
    public static let pullRequestTemplate = "## What changed\n\n## Why\n\n## How it was tested\n"
    /// Renovate finds the ecosystems itself and works on GitHub, GitLab and Bitbucket once its app or bot is installed.
    public static let renovate = "{\n  \"$schema\": \"https://docs.renovatebot.com/renovate-schema.json\",\n  \"extends\": [\"config:recommended\"],\n  \"schedule\": [\"before 6am on monday\"]\n}\n"
    /// Other places Renovate reads its config from; any of them means it is already set up.
    static let otherRenovatePaths = [".github/renovate.json", ".gitlab/renovate.json", "renovate.json5", ".renovaterc", ".renovaterc.json"]
    /// Dependabot only knows GitHub; the ecosystem names are its own.
    public static func dependabot(stack: ProjectStack) -> String? {
        let eco: String
        switch stack { case .swift: eco = "swift"; case .node: eco = "npm"; case .python: eco = "pip"; case .rust: eco = "cargo"; case .go: eco = "gomod"; case .java: eco = "gradle"; case .other: return nil }
        return "version: 2\nupdates:\n  - package-ecosystem: \"\(eco)\"\n    directory: \"/\"\n    schedule:\n      interval: weekly\n  - package-ecosystem: \"github-actions\"\n    directory: \"/\"\n    schedule:\n      interval: weekly\n"
    }
}
