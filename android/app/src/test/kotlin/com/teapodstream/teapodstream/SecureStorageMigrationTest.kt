package com.teapodstream.teapodstream

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SecureStorageMigrationTest {
    private val prefix = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg"
    private val keysets = listOf(
        "__androidx_security_crypto_encrypted_prefs_key_keyset__",
        "__androidx_security_crypto_encrypted_prefs_value_keyset__",
    )

    @Test
    fun anEntryWithAnEncryptedNameLeftWithoutTheFlagIsPending() {
        assertTrue(SecureStorageMigration.isPending(false, keysets + "${prefix}_profiles_v1" + "AU8zk1Lq2xFv0e=="))
    }

    @Test
    fun movedEntriesKeysetsAndMarkersAreNotPending() {
        assertFalse(
            SecureStorageMigration.isPending(
                false,
                keysets + "${prefix}_profiles_v1" + "FlutterSecureSAlgorithmKey" + "FlutterSecureSAlgorithmStorage",
            ),
        )
        assertFalse(SecureStorageMigration.isPending(false, emptyList()))
    }

    @Test
    fun v9EntriesWithNothingMovedAreNotPending() {
        // Nothing moved (a move that failed on its first key, or a v9 store the plugin can't open): nothing reads as
        // missing, and a store the plugin never moves would block the load forever.
        assertFalse(SecureStorageMigration.isPending(false, keysets + "AU8zk1Lq2xFv0e==" + "Bc9x0Pq=="))
    }

    @Test
    fun aMoveUnfinishedForMoreThanTheBoundIsNotWaitedFor() {
        for (n in 1..SecureStorageMigration.MAX_LAUNCHES) assertTrue(SecureStorageMigration.withinBound(n))
        assertFalse(SecureStorageMigration.withinBound(SecureStorageMigration.MAX_LAUNCHES + 1))
    }

    @Test
    fun eachLaunchCountsOnceWhateverAsksInBetween() {
        // Two activities in one process (the VPN service keeps it): each counts once, asked again or alternating.
        val first = Any()
        val second = Any()
        assertEquals(1, SecureStorageMigration.countLaunch(first, 0))
        assertEquals(1, SecureStorageMigration.countLaunch(first, 1))
        assertEquals(2, SecureStorageMigration.countLaunch(second, 1))
        assertEquals(2, SecureStorageMigration.countLaunch(first, 2))
        assertEquals(2, SecureStorageMigration.countLaunch(second, 2))
    }

    @Test
    fun theFlagEndsIt() {
        assertFalse(SecureStorageMigration.isPending(true, keysets + "AU8zk1Lq2xFv0e=="))
    }
}
