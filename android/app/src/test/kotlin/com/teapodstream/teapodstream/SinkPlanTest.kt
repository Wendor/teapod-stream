package com.teapodstream.teapodstream

import org.junit.Assert.assertEquals
import org.junit.Test

class SinkPlanTest {
    private val T = true
    private val F = false

    private fun row(proxyOnly: Boolean, reconnect: Boolean, held: Boolean, same: Boolean, expected: SinkPlan) =
        assertEquals("proxyOnly=$proxyOnly reconnect=$reconnect held=$held same=$same", expected,
            SinkPlan.of(proxyOnly, reconnect, previousTunHeld = held, sameParams = same))

    @Test
    fun everyCombination() {
        //  proxyOnly reconnect held same
        row(F, F, F, F, SinkPlan.ESTABLISH)
        row(F, F, F, T, SinkPlan.ESTABLISH)
        row(F, F, T, F, SinkPlan.ESTABLISH)
        row(F, F, T, T, SinkPlan.ESTABLISH)
        row(F, T, F, F, SinkPlan.ESTABLISH)
        row(F, T, F, T, SinkPlan.ESTABLISH)
        row(F, T, T, F, SinkPlan.ESTABLISH)
        row(F, T, T, T, SinkPlan.REUSE)
        row(T, F, F, F, SinkPlan.NONE)
        row(T, F, F, T, SinkPlan.NONE)
        row(T, F, T, F, SinkPlan.NONE)
        row(T, F, T, T, SinkPlan.NONE)
        row(T, T, F, F, SinkPlan.NONE)
        row(T, T, F, T, SinkPlan.NONE)
        row(T, T, T, F, SinkPlan.NONE)
        row(T, T, T, T, SinkPlan.NONE)
    }
}
