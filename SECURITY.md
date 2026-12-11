# Security Policy

## Supported Versions

Security fixes go to the latest release. Please upgrade before reporting.

| Version | Supported |
|---------|-----------|
| Latest release | ✅ |
| Older releases | ❌ |

## What is sensitive here

`supabase_crashlytics` sends crash reports, analytics events and performance
traces from apps to a Supabase project with the anon key, and shows them to
the project's admins in the dashboard. A flaw that lets a caller with the
anon key read any stored report, event, trace or install, change an issue,
call a `crashlytics_dash_*` function without being in `crashlytics_admins`,
get past the ingest limits (batch size, rate limit) or make ingest store an
item that the validation of `docs/contract.md` refuses, is a vulnerability.
So is the client sending something an app turned off with the consent
switches, a native crash handler that a crafted report file or metadata can
make write outside its reports directory, and anything in how this
repository builds and publishes the package or deploys the dashboard. That
the anon key lets anyone send made-up reports, within the limits, is
documented, not a vulnerability.

## Reporting a Vulnerability

**Preferred:** GitHub's
[private vulnerability reporting](https://github.com/Franklyn-R-Silva/supabase_crashlytics/security/advisories/new)
("Report a vulnerability" under the Security tab).

**Or** email the maintainer at franklyn.dev.mobile@gmail.com. Either way, include:

- A description of the vulnerability and its impact
- Steps to reproduce (a minimal sample is ideal)
- The `supabase_crashlytics`, Flutter and Supabase versions affected

Please do not open a public issue for a vulnerability.

## Response Expectations

- **Acknowledgement:** within 5 business days
- **Assessment & fix timeline:** communicated after triage
- **Disclosure:** coordinated. Reporters are credited unless they prefer to
  stay anonymous.
