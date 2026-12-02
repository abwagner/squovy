# Contributing to Squovy

Use [GitHub Issues](https://github.com/abwagner/squovy/issues) for bugs and feature
requests. For a bug, include your Squovy and iOS versions, steps to reproduce,
and what you expected to happen. Use fictional library data in examples and
leave out credentials, private server addresses, and identifying screenshots.
See the [security policy](SECURITY.md) to report a vulnerability privately.

Fork the repository, create a branch, and open a pull request against `main`.
Keep larger changes in small, reviewable commits with their tests. Describe
what each commit changes and how you checked it. The repository maintainer
merges pull requests.

Use Xcode 27 and an installed iPhone simulator. Open `Tentacle.xcodeproj` and
test the `Tentacle` scheme with the `CarPlay` configuration. The GitHub check
builds the CarPlay release configuration and runs the iPhone simulator tests
without signing. Use fictitious or mocked data for automated tests. If you
change `project.yml`, run `xcodegen generate` and include the resulting project
changes.
