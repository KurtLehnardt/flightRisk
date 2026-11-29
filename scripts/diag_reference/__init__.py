"""Python reference for the phone diagnostics pipeline (docs/design/phone-mission/diagnostics.md).

The modules here are the executable form of the diagnostics spec. ``scripts/make_diag_vectors.py``
runs them over hand-authored inputs and writes the expected outputs to ``tests/fixtures/diag/``.
The Kotlin core (``mobile/mission``, package ``com.flightrisk.mission.diag``) and the Swift core
(``ios/FlightRiskGround/Sources/MissionCore/Diag``) are tested against those files, so the two apps
cannot drift from each other or from this reference.

Every module that produces a fixture file exposes ``OUTPUTS``, a mapping from the file name to a
function that returns the JSON document. The functions are pure and deterministic.
"""
