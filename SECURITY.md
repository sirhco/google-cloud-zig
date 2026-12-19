# Security policy

## Supported versions

Only the latest release gets security fixes. Before 1.0, that means the newest
0.x version, so a fix may come with other changes to the API.

## Reporting a vulnerability

Please report a vulnerability privately, through
[GitHub's private vulnerability reporting](https://github.com/sirhco/google-cloud-zig/security/advisories/new).
Do not open a public issue.

Include what you can of:

- the module and function affected, and the commit or version;
- how to reproduce it, ideally with a short program;
- what an attacker could do with it.

Do not include real credentials, access tokens or service account keys, even
expired ones.

This is a personal project, so there is no guaranteed response time. You should
get a first answer within a week. Once a fix is released, the advisory is
published, with credit to you unless you ask otherwise.

## Scope

In scope is the code in this repository, for example:

- how credentials, key files and access tokens are found, used, stored in memory
  or written to diagnostics;
- how requests are built, such as path and query values that could change which
  resource or host a request goes to;
- how responses from Google, or from an endpoint set in `ClientOptions`, are read;
- the code generator, and the build steps that fetch and run tools.

Out of scope:

- vulnerabilities in Google Cloud services themselves. Report those to
  [Google's Vulnerability Reward Program](https://bughunters.google.com/).
- bugs in the Zig compiler or standard library, which belong
  [upstream](https://github.com/ziglang/zig). If this library is affected, a
  report here is still welcome.

This library is not an official Google product.
