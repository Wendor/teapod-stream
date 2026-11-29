package com.teapodstream.teapodstream

import android.app.Activity
import android.content.Context

/**
 * Whether flutter_secure_storage (10.x) is midway through moving its v9 (EncryptedSharedPreferences) data. The plugin
 * moves it key by key (written under its prefix, then removed from v9) and sets its "migrated" flag only after the last
 * one; a migration that failed midway reads from the old store for that session, where the keys already moved are
 * missing — Dart must not take them as empty then (`ProfileNotifier`). The next launch resumes the migration.
 *
 * Nothing moved yet (v9 entries only) is not pending: the plugin then reads a complete v9 store, or — when it can't
 * open v9 at all — its own store, and never moves anything. A move that stays unfinished for [MAX_LAUNCHES] launches in
 * a row is taken as one that never finishes: reported as not pending, so the app writes to the store the plugin uses
 * instead of waiting forever. Reads the plugin's files, never writes them; counts the launches in its own preferences.
 */
internal object SecureStorageMigration {
    private const val DATA_PREFS = "FlutterSecureStorage"
    private const val CONFIG_PREFS = "FlutterSecureStorageConfiguration:$DATA_PREFS"
    private const val LEGACY_CONFIG_PREFS = "FlutterSecureStorageConfiguration"
    private const val MIGRATED = "ENCRYPTED_PREFERENCES_MIGRATED"
    private const val KEY_PREFIX = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg"
    private const val MARKER_PREFIX = "FlutterSecureSAlgorithm"
    private const val ESP_KEYSET_PREFIX = "__androidx_security_crypto_encrypted_prefs_"
    private const val GUARD_PREFS = "secure_storage_guard"
    private const val LAUNCHES = "pending_launches"
    const val MAX_LAUNCHES = 3

    /**
     * The launches already counted: Dart asks several times per launch. A launch is an activity with its Flutter
     * engine — the plugin retries the move in each — not a process, which the VPN service keeps alive across UI
     * launches. Weak keys: a finished activity leaves the set.
     */
    private val counted: MutableSet<Any> = java.util.Collections.newSetFromMap(java.util.WeakHashMap())

    fun pending(activity: Activity): Boolean {
        val raw = rawPending(activity)
        val guard = activity.getSharedPreferences(GUARD_PREFS, Context.MODE_PRIVATE)
        if (!raw) {
            synchronized(this) { counted.clear() }
            if (guard.contains(LAUNCHES)) guard.edit().remove(LAUNCHES).apply()
            return false
        }
        val launches = synchronized(this) {
            val stored = guard.getInt(LAUNCHES, 0)
            countLaunch(activity, stored).also { if (it != stored) guard.edit().putInt(LAUNCHES, it).apply() }
        }
        return withinBound(launches).also {
            if (!it) android.util.Log.w("SecureStorage", "v9 migration unfinished for $launches launches: not waiting for it")
        }
    }

    /** The launches after [launch] asks, [stored] before: each launch counts once, whatever asks in between. */
    @Synchronized
    fun countLaunch(launch: Any, stored: Int): Int = if (counted.add(launch)) stored + 1 else stored

    /** A move unfinished for more than [MAX_LAUNCHES] launches in a row never finishes. */
    fun withinBound(launches: Int): Boolean = launches <= MAX_LAUNCHES

    private fun rawPending(context: Context): Boolean {
        val config = context.getSharedPreferences(CONFIG_PREFS, Context.MODE_PRIVATE)
        val migrated = if (config.contains(MIGRATED)) {
            config.getBoolean(MIGRATED, false)
        } else {
            context.getSharedPreferences(LEGACY_CONFIG_PREFS, Context.MODE_PRIVATE).getBoolean(MIGRATED, false)
        }
        return isPending(migrated, context.getSharedPreferences(DATA_PREFS, Context.MODE_PRIVATE).all.keys)
    }

    /**
     * [dataKeys] — the raw keys of the plugin's data file, which v9 and v10 share: v10 entries carry the plugin's
     * prefix in clear, v9 entries have encrypted names; besides them only v9's keysets and the plugin's old markers.
     * Pending: the flag unset, and both a moved entry and a v9 one left.
     */
    fun isPending(migrated: Boolean, dataKeys: Collection<String>): Boolean =
        !migrated && dataKeys.any { it.startsWith(KEY_PREFIX) } && dataKeys.any {
            !it.startsWith(KEY_PREFIX) && !it.startsWith(MARKER_PREFIX) && !it.startsWith(ESP_KEYSET_PREFIX)
        }
}
