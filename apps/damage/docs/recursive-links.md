# Recursive link checks

Use this scenario to catch broken links on a site you operate. Change the server
to your authorized origin and the starting path to the page you want to test.

```gherkin
Feature: Check internal navigation

  Scenario: Readers can follow links up to two clicks from the home page
    Given I am using server "https://damagebdd.com"
    When I recursively check links from "/" to depth "2" with at most "50" requests
    Then there should be no broken links
```

The runnable example is in `priv/features/verification/recursive-links.feature`.
The `When` step collects the findings. Keep the `Then` step to make broken
links, failed requests and incomplete checks fail the scenario.

## Before running

Use the account's exact-host DNS proof in Domains or an operator grant for
the account and origin in `monitor_targets`. See the
[monitor target settings](../doc/schedule-starters.md#target-authorization).
Private targets require a separate explicit grant for a literal IP origin.
Each run checks ownership and pins the approved address. Use concurrency 1.

The crawler sends anonymous GETs with the original Host and HTTPS identity.
It uses no scenario credentials, cookies or proxy, and ignores any setting
that disables TLS verification. Only use it where GET requests are safe.
Paths and the Gherkin text appear in reports. Keep secrets out of both.

## Choosing coverage

- The starting path begins with one slash and is relative to the server origin.
  A start of `/docs/` may follow links outside that directory on the same site.
- Depth 0 checks the start alone. Depth 1 includes its direct links. Depth 2
  also checks links from those pages. The maximum depth is 8.
- Set a limit of 1 through 200 requests. This includes the start, each
  distinct redirect hop and failed attempts. Dry run quotes the full limit
  for the crawl step without network access. Live metering uses one standard
  step unit per attempted URL. The other steps use normal step pricing.
- The crawler visits pages breadth first and fetches each normalized URL
  once. It preserves distinct queries and drops fragments. Same-origin
  redirects can take up to five hops without consuming link depth.
- It reads static HTML and XHTML `a[href]` and `area[href]` links, respects the
  first `base[href]`, and decodes common and numeric character references.
  It skips external links, non-HTTP schemes and fragment-only links. It does
  not run JavaScript, inspect asset URLs, verify fragment IDs or implement a
  browser's complete HTML parser. An HTML page with no links can pass.
- The check allows 60 seconds after target setup, up to 3 seconds to connect
  and 7 seconds for each response, 1 MiB per response including downloads,
  and 2,048 link references per parsed page. If a limit prevents the requested
  coverage, the assertion fails. Reduce depth or start at a smaller section.

## Reading failures

```text
Link check made 5 requests, found 1 failure
HTTP 404 https://damagebdd.com/docs/missing linked from https://damagebdd.com/docs/
```

The example above is illustrative. A successful destination returns HTTP
2xx. Errors include HTTP failures, network or TLS errors, malformed URLs,
redirect loops, missing locations and redirects outside the authorized
origin. The crawler never follows an off-site redirect. The assertion also
rejects an incomplete crawl even when every checked link returned 2xx.

The `link_check` context map and formatter output include request, redirect,
skip and failure counts, a completeness flag, and the first 25 findings.
The assertion shows up to five findings. For incomplete checks, inspect
`incomplete` and `stopped_at` for the first limit or parsing issue. The report
omits response bodies and headers and redacts URL queries. It preserves the
previous HTTP response in the scenario context.

## Build and test

The module uses the existing `damage_monitor_target` and bounded
`damage_gun:request/7` implementation. The runner discovers compiled
`steps_*.beam` files on its code path. Build and deploy as usual, regenerating
the step catalog manifest if you strip debug information for release.

```sh
rebar3 compile
rebar3 eunit --module=damage_link_html_tests,damage_linkcheck_tests,damage_linkcheck_http_tests
```

The HTTP test grants a temporary loopback origin, exercises a broken and a
repaired site, and restores the original configuration. It needs no public site.
