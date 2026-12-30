package com.colorlink

import org.junit.Assert.assertEquals
import org.junit.Test

class ComputerNetworksTest {
    @Test
    fun forgetsTheLeastRecentlyUsedNetwork() {
        val eight = (1..8).map { "n$it" }
        // 又用到 n1：挪到最后，不会先被忘掉
        val used = ComputerNetworks.remembered(eight, "n1")
        assertEquals((2..8).map { "n$it" } + "n1", used)
        assertEquals((3..8).map { "n$it" } + "n1" + "new", ComputerNetworks.remembered(used, "new"))
        assertEquals(used, ComputerNetworks.remembered(used, "n1"))
    }
}
