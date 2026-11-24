"""The margin by which the autopilot's own fence must contain the edge's geofence.

``failsafe_problems`` in ``flightrisk.drone.autopilot`` checks that the
autopilot's horizontal fence contains the edge's square geofence. This module
holds only that margin, read from the registry row
``envelope.autopilot_fence_margin_cm``, and the fence radius it implies. The
fence checks themselves stay in ``flightrisk.drone.autopilot``, and nothing
here uploads a fence to the autopilot.
"""
from __future__ import annotations

import math

from flightrisk.params import table as _registry
from flightrisk.params.spec import ParamSpec

__all__ = ["FENCE_MARGIN_M", "fence_needed_m"]


def _registry_row(param_id: str) -> ParamSpec:
    """The registry row ``param_id``, looked up in the table at call time."""
    for spec in _registry.TABLE:
        if spec.id == param_id:
            return spec
    raise KeyError(f"no registry row {param_id!r}")


#: The autopilot's own horizontal fence must contain the edge's square
#: geofence (corners at sqrt(2) times the half-width) plus this margin, in
#: metres. It is the generic multirotor default of the row, converted from
#: centimetres.
FENCE_MARGIN_M = _registry_row("envelope.autopilot_fence_margin_cm").defaults[_registry.G] / 100.0


def fence_needed_m(geofence_cm: float | None) -> float | None:
    """The smallest autopilot fence radius in metres that contains the edge's geofence, or None without one."""
    return None if geofence_cm is None else math.sqrt(2) * geofence_cm / 100.0 + FENCE_MARGIN_M
