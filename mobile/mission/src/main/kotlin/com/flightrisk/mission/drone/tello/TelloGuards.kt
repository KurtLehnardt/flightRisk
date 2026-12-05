package com.flightrisk.mission.drone.tello

import com.flightrisk.mission.params.ParamValue
import com.flightrisk.mission.params.PhoneParams

/**
 * The Tello tuning values. They come from the FACT and READ_ONLY registry rows and from module constants
 * of `flightrisk/drone/tello.py`, and they are never shown to a user: nothing outside the Tello adapter
 * reads this class.
 */
data class TelloParams(
    val moveMinCm: Int = 20,
    val moveMaxCm: Int = 500,
    val commandReplyTimeoutMs: Long = 7_000,
    val takeoffReplyTimeoutMs: Long = 20_000,
    val takeoffLateMs: Long = 10_000,
    val settleSamples: Int = 5,
    val settleToleranceCm: Int = 10,
    val settleTimeoutMs: Long = 5_000,
    val stateFreshMs: Long = 500,
    val settleMinGapMs: Long = 50,
    val settleBurstGapMs: Long = 10,
    val groundHeightCm: Int = 10,
    val groundTofCm: Int = 30,
    val tofOutOfRangeCm: Int = 6553,
    val descentClearanceCm: Int = 50,
    val refusalRetries: Int = 2,
    val refusalHoldMs: Long = 2_500,
    val refusalsPerFlight: Int = 2,
    val keepaliveIntervalMs: Long = 10_000,
    val landAttempts: Int = 3,
    val linkLossMs: Long = 3_000,
) {
    val settle: SettleParams
        get() = SettleParams(
            samples = settleSamples,
            toleranceCm = settleToleranceCm,
            timeoutMs = settleTimeoutMs,
            freshMs = stateFreshMs,
            minGapMs = settleMinGapMs,
            burstGapMs = settleBurstGapMs,
            groundHeightCm = groundHeightCm,
            groundTofCm = groundTofCm,
            tofOutOfRangeCm = tofOutOfRangeCm,
        )

    companion object {
        /** The registry's `envelope.ceiling_cm` for the Tello profile. */
        fun defaultCeilingCm(): Int =
            (PhoneParams.rowsById.getValue("envelope.ceiling_cm").defaults.getValue(PhoneParams.PROFILE_TELLO) as ParamValue.Num).value.toInt()

        /** The values of the registry's `tello` profile; move limits and SDK timings are module constants. */
        fun fromRegistry(): TelloParams {
            fun num(id: String): Double {
                val value = PhoneParams.rowsById.getValue(id).defaults.getValue(PhoneParams.PROFILE_TELLO)
                return (value as ParamValue.Num).value
            }
            return TelloParams(
                takeoffReplyTimeoutMs = (num("takeoff.reply_timeout_s") * 1000).toLong(),
                takeoffLateMs = (num("takeoff.late_s") * 1000).toLong(),
                settleSamples = num("takeoff.settle_samples").toInt(),
                settleToleranceCm = num("takeoff.settle_tolerance_cm").toInt(),
                settleTimeoutMs = (num("takeoff.settle_timeout_s") * 1000).toLong(),
                groundHeightCm = num("tello.ground_height_cm").toInt(),
                groundTofCm = num("tello.ground_tof_cm").toInt(),
                descentClearanceCm = num("takeoff.descent_clearance_cm").toInt(),
                refusalRetries = num("takeoff.refusal_retries").toInt(),
                refusalHoldMs = (num("takeoff.refusal_hold_s") * 1000).toLong(),
                refusalsPerFlight = num("tello.refusals_per_flight").toInt(),
                keepaliveIntervalMs = PhoneParams.TELLO_KEEPALIVE_S * 1000L,
                linkLossMs = (num("link.loss_detect_s") * 1000).toLong(),
            )
        }
    }
}

/** The inputs of the settle guard that vary with the registry (the case file's `params`). */
data class SettleParams(
    val samples: Int,
    val toleranceCm: Int,
    val timeoutMs: Long,
    val freshMs: Long,
    val minGapMs: Long,
    val burstGapMs: Long,
    val groundHeightCm: Int,
    val groundTofCm: Int,
    val tofOutOfRangeCm: Int,
)

/** One state packet with the monotonic time it arrived at. [h] and [tof] are null when absent. */
data class StateReading(val atMs: Long, val h: Int?, val tof: Int?)

sealed interface TakeoffReplyDecision {
    data object Settle : TakeoffReplyDecision
    data class Land(val reason: String) : TakeoffReplyDecision
}

sealed interface SettleDecision {
    data class Settled(val h: Int, val tof: Int?) : SettleDecision
    data class Wait(val reason: String) : SettleDecision
    data class Land(val reason: String) : SettleDecision
}

sealed interface SlotDecision {
    data object None : SlotDecision
    data class Move(val direction: String, val distanceCm: Int) : SlotDecision
    data class Land(val reason: String) : SlotDecision
}

enum class RefusalStep(val wire: String) {
    SLOT("slot"),
    LANE("lane"),
    RETURN("return"),
}

sealed interface RefusalDecision {
    val flightRefusals: Int

    data class Retry(val holdMs: Long, override val flightRefusals: Int) : RefusalDecision
    data class Land(val reason: String, override val flightRefusals: Int) : RefusalDecision
}

/** One step of the way back: a move, or the final land. */
sealed interface ReturnStep {
    data class Move(val direction: String, val distanceCm: Int) : ReturnStep
    data object Land : ReturnStep
}

enum class LandOutcome { OK, REFUSED, TIMEOUT }

/**
 * The pure guards of the Tello adapter (spec section 5.2), ported from `flight_guards.py`,
 * `tello.py` (`settled_height`) and `lane_flight.py` and pinned by `tello_scenarios.json`.
 */
object TelloGuards {
    private val TRANSIENT_REFUSALS = setOf("error no valid imu", "error not joystick")

    /** Whether a reply is an acknowledgement. */
    fun isOk(reply: String?): Boolean = reply != null && reply.trim().equals("ok", ignoreCase = true)

    /** Lower case, with runs of whitespace collapsed, so refusals compare regardless of case and spacing. */
    fun normalizeReply(reply: String): String = reply.trim().lowercase().split(Regex("\\s+")).joinToString(" ")

    fun takeoffReply(reply: String?, replyAfterMs: Long, lateMs: Long): TakeoffReplyDecision = when {
        reply == null -> TakeoffReplyDecision.Land("takeoff_timeout")
        !isOk(reply) -> TakeoffReplyDecision.Land("takeoff_refused")
        replyAfterMs > lateMs -> TakeoffReplyDecision.Land("takeoff_late")
        else -> TakeoffReplyDecision.Settle
    }

    private fun tofValid(tof: Int?): Boolean = tof != null && tof > 0

    private fun lifted(reading: StateReading, params: SettleParams): Boolean {
        val h = reading.h
        if (h == null || h <= params.groundHeightCm) return false
        return !(tofValid(reading.tof) && reading.tof!! <= params.groundTofCm)
    }

    fun settle(params: SettleParams, sinceMs: Long, nowMs: Long, packets: List<StateReading>): SettleDecision {
        val readings = packets.filter { it.h != null && it.atMs > sinceMs && it.atMs <= nowMs }
        val reject = settleReject(params, nowMs, readings)
        if (reject == null) {
            val window = readings.takeLast(params.samples)
            val tofs = window.map { it.tof }
            val usable = tofs.all { tofValid(it) && it!! < params.tofOutOfRangeCm }
            return SettleDecision.Settled(window.last().h!!, if (usable) tofs.minOf { it!! } else null)
        }
        if (nowMs - sinceMs >= params.timeoutMs) return SettleDecision.Land("unsettled")
        return SettleDecision.Wait(reject)
    }

    private fun settleReject(params: SettleParams, nowMs: Long, readings: List<StateReading>): String? {
        if (params.samples < 1 || readings.size < params.samples) return "too_few"
        val window = readings.takeLast(params.samples)
        if (nowMs - window.last().atMs > params.freshMs) return "stale"
        val gaps = window.zipWithNext { a, b -> b.atMs - a.atMs }
        if (gaps.any { it > params.freshMs }) return "gap"
        if (gaps.any { it < params.burstGapMs }) return "burst"
        if (window.last().atMs - window.first().atMs < (params.samples - 1) * params.minGapMs) return "span"
        if (!window.all { lifted(it, params) }) return "not_lifted"
        val heights = window.map { it.h!! }
        if (heights.max() - heights.min() > params.toleranceCm) return "h_drift"
        val tofs = window.map { it.tof }
        if (tofs.all { tofValid(it) && it!! < params.tofOutOfRangeCm }) {
            val values = tofs.map { it!! }
            if (values.max() - values.min() > params.toleranceCm) return "tof_drift"
        }
        return null
    }

    fun slotMove(
        h: Int,
        tof: Int?,
        slotCm: Int,
        ceilingCm: Int,
        minMoveCm: Int,
        maxMoveCm: Int,
        clearanceCm: Int,
        tofOutOfRangeCm: Int = 6553,
    ): SlotDecision {
        val delta = slotCm - h
        if (kotlin.math.abs(delta) < minMoveCm) return SlotDecision.None
        if (delta > 0) {
            if (h + delta > ceilingCm) return SlotDecision.Land("ceiling")
            return SlotDecision.Move("up", delta.coerceAtMost(maxMoveCm))
        }
        val distance = -delta
        val usable = tofValid(tof) && tof!! < tofOutOfRangeCm
        if (!usable || distance > tof!! - clearanceCm) return SlotDecision.Land("descent_clearance")
        return SlotDecision.Move("down", distance.coerceAtMost(maxMoveCm))
    }

    fun refusal(
        reply: String,
        step: RefusalStep,
        retriesDone: Int,
        flightRefusalsBefore: Int,
        refusalRetries: Int,
        refusalsPerFlight: Int,
        refusalHoldMs: Long,
    ): RefusalDecision {
        if (normalizeReply(reply) !in TRANSIENT_REFUSALS) {
            return RefusalDecision.Land("refused", flightRefusalsBefore)
        }
        val count = flightRefusalsBefore + 1
        if (step != RefusalStep.SLOT) return RefusalDecision.Land("not_retried", count)
        if (retriesDone >= refusalRetries) return RefusalDecision.Land("retries_used", count)
        if (count > refusalsPerFlight) return RefusalDecision.Land("flight_cap", count)
        return RefusalDecision.Retry(refusalHoldMs, count)
    }

    /**
     * The way back to the takeoff point: x first, then y, each split as evenly as possible into moves of at
     * most [maxMoveCm]. An axis under [minMoveCm] overshoots by [minMoveCm] and comes back. Ends with the land.
     */
    fun returnMoves(
        xCm: Int,
        yCm: Int,
        homeXCm: Int,
        homeYCm: Int,
        minMoveCm: Int,
        maxMoveCm: Int,
    ): List<ReturnStep> {
        val steps = ArrayList<ReturnStep>()
        axis(homeXCm - xCm, "right", "left", minMoveCm, maxMoveCm, steps)
        axis(homeYCm - yCm, "forward", "back", minMoveCm, maxMoveCm, steps)
        steps.add(ReturnStep.Land)
        return steps
    }

    private fun axis(
        delta: Int,
        positive: String,
        negative: String,
        minMoveCm: Int,
        maxMoveCm: Int,
        out: MutableList<ReturnStep>,
    ) {
        if (delta == 0) return
        val forward = if (delta > 0) positive else negative
        val backward = if (delta > 0) negative else positive
        val distance = kotlin.math.abs(delta)
        if (distance < minMoveCm) {
            out.add(ReturnStep.Move(forward, distance + minMoveCm))
            out.add(ReturnStep.Move(backward, minMoveCm))
            return
        }
        val parts = (distance + maxMoveCm - 1) / maxMoveCm
        val base = distance / parts
        val extra = distance % parts
        for (i in 0 until parts) out.add(ReturnStep.Move(forward, base + if (i < extra) 1 else 0))
    }

    fun keepaliveDue(nowMs: Long, lastSentMs: Long, intervalMs: Long, busy: Boolean): Boolean =
        !busy && nowMs - lastSentMs >= intervalMs

    /** The outcome of a land that sent [attempts] commands and read [replies] (null is no answer). */
    fun landOutcome(attempts: Int, replies: List<String?>): Pair<Int, LandOutcome> {
        var sends = 0
        var last: String? = null
        while (sends < attempts) {
            last = replies.getOrNull(sends)
            sends++
            if (isOk(last)) return sends to LandOutcome.OK
        }
        return sends to if (last == null) LandOutcome.TIMEOUT else LandOutcome.REFUSED
    }

    /**
     * Whether a reply can never answer a flight command: empty, unprintable, "unknown command", or the late
     * answer to a read command such as `temp?` or `battery?`.
     */
    fun isStrayReply(reply: String): Boolean {
        if (reply.isBlank() || reply.lowercase().startsWith("unknown command")) return true
        if (QUERY_REPLIES.any { it.matches(reply) }) return true
        return reply.contains('�') || reply.any { it.isISOControl() }
    }

    private val QUERY_REPLIES = listOf(
        Regex("^\\s*-?\\d+\\s*~\\s*-?\\d+\\s*C?\\s*$", RegexOption.IGNORE_CASE),
        Regex("^\\s*-?\\d+(?:\\.\\d+)?\\s*(?:dm|cm|mm|m|s|%|c)?\\s*$", RegexOption.IGNORE_CASE),
        Regex("^\\s*(?:[a-z]+\\s*:\\s*-?\\d+(?:\\.\\d+)?\\s*;\\s*)+$", RegexOption.IGNORE_CASE),
    )
}
