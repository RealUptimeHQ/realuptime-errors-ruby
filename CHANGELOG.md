# Changelog

## 0.1.5 (2026-12-31)


### Bug Fixes

* **errors:** give a new thread its own event context on every version
* **errors:** keep the event context while a response is streamed
* keep user, tags, context and breadcrumbs per request, job and thread
* keep user, tags, context and breadcrumbs per request, job and thread

## 0.1.4 (2026-12-30)


### Bug Fixes

* **errors:** a capture or flush never waits for events other threads add later (REA-2348)
* **errors:** one event that is too large no longer blocks the ones after it (REA-2348)
* **errors:** one event that is too large no longer blocks the ones after it (REA-2348)

## 0.1.3 (2026-12-23)


### Bug Fixes

* **errors:** scrub credential values in JSON, dict, colon and Authorization text (REA-2171)

## 0.1.2 (2026-11-13)


### Bug Fixes

* **errors:** scrub credential values in name=value text and query strings (REA-1260)

## 0.1.1 (2026-09-25)

### Features

* Scrubbing: a case-insensitive key-name denylist (password, secret, token, api key, authorization, credential, private key, access key, session) is applied before the pattern scrub, matching whole camelCase or snake_case segments.
* Scrubbing: new pattern rules for AWS access key ids, Stripe webhook signing secrets and credentials in URL userinfo.
* Documentation and examples name the dedicated intake host, `ingest.realuptime.io`. DSNs already issued keep working.

## 0.1.0 (2026-08-24)

First published release.

### Features

* Error capture for Rails, Rack and Sidekiq, standard library only.
* Scrub-by-default for sensitive values before an event leaves the process.
* Bounded buffering with honest drop counters.
