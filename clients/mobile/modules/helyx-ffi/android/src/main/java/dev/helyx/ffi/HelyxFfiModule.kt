package dev.helyx.ffi

import android.content.Context
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.util.Base64
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import expo.modules.kotlin.exception.CodedException
import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition
import org.json.JSONObject
import java.lang.reflect.Modifier
import uniffi.helyx_client_ffi.AskAnswer
import uniffi.helyx_client_ffi.Connection
import uniffi.helyx_client_ffi.DiffScope
import uniffi.helyx_client_ffi.FormAnswerItem
import uniffi.helyx_client_ffi.InteractionMode
import uniffi.helyx_client_ffi.NetException
import uniffi.helyx_client_ffi.NetListener
import uniffi.helyx_client_ffi.NewWorktree
import uniffi.helyx_client_ffi.OrganizeAction
import uniffi.helyx_client_ffi.PairingStorage
import uniffi.helyx_client_ffi.PermissionMode
import uniffi.helyx_client_ffi.Route
import uniffi.helyx_client_ffi.Snapshot
import uniffi.helyx_client_ffi.Transcribe
import uniffi.helyx_client_ffi.pairingName

/**
 * The Expo module over the UniFFI `Connection` of `clients/rust/ffi`: one
 * connection at a time, its operations as async functions, and each snapshot
 * as the `onSnapshot` event. The state of each pairing lives in
 * EncryptedSharedPreferences, whose key is in the Android Keystore.
 */
class HelyxFfiModule : Module() {
  private val lock = Any()
  private var connection: Connection? = null

  private val context: Context
    get() = appContext.reactContext ?: throw CodedException("NoContext", "the app context is gone", null)

  override fun definition() = ModuleDefinition {
    Name("HelyxFfi")
    Events("onSnapshot")

    OnDestroy { replace(null) }

    // Connect.

    AsyncFunction("connectLocal") { address: String, port: Int, token: String, fallbacks: List<Map<String, Any?>> ->
      val routes = Decode.routes(fallbacks)
      val listener = Forwarder(this@HelyxFfiModule)
      replace(
        if (routes.isEmpty()) Connection(address, Decode.port(port), token, listener)
        else Connection.newWithFallbacks(address, Decode.port(port), token, routes, listener),
      )
    }

    AsyncFunction("connectPair") { link: String, _: List<Map<String, Any?>> ->
      val name = pairingName(link)
      replace(Connection.pair(link, KeystorePairing(context), Forwarder(this@HelyxFfiModule)))
      name
    }

    AsyncFunction("connectPaired") { name: String, fallbacks: List<Map<String, Any?>> ->
      val state = KeystorePairing(context).load(name)
        ?: throw CodedException("NoPairing", "the pairing $name has no saved state; pair again", null)
      val routes = Decode.routes(fallbacks)
      val listener = Forwarder(this@HelyxFfiModule)
      replace(Connection.pairedWithStorage(state, routes, KeystorePairing(context), listener))
    }

    AsyncFunction("disconnect") { replace(null) }
    AsyncFunction("forgetPairing") { name: String -> KeystorePairing(context).forget(name) }
    AsyncFunction("pairingName") { link: String -> pairingName(link) }

    // Commands with no send number.

    AsyncFunction("follow") { session: String -> current().follow(session) }
    AsyncFunction("liveSessions") { current().liveSessions() }
    AsyncFunction("savedSessions") { after: String? -> current().savedSessions(after) }
    AsyncFunction("listWorktrees") { cwd: String -> current().listWorktrees(cwd) }
    AsyncFunction("becameActive") { current().becameActive() }

    Function("hasOtaCodeSigning") {
      try {
        val ctx = appContext.reactContext ?: return@Function false
        val appInfo = ctx.packageManager.getApplicationInfo(ctx.packageName, PackageManager.GET_META_DATA)
        val cert = appInfo.metaData?.getString("expo.modules.updates.CODE_SIGNING_CERTIFICATE")
        !cert.isNullOrBlank()
      } catch (_: Exception) {
        false
      }
    }

    // Operations: each gives the number of its send.

    AsyncFunction("startSession") { cwd: String? -> current().startSession(cwd).toDouble() }
    AsyncFunction("startSessionWith") { cwd: String?, model: String?, worktree: Map<String, Any?>?, permission: String, effort: String? ->
      current().startSessionWith(cwd, model, worktree?.let(Decode::worktree), Decode.permission(permission), effort).toDouble()
    }
    AsyncFunction("resumeSession") { id: String -> current().resumeSession(id).toDouble() }
    AsyncFunction("resumeFolder") { cwd: String -> current().resumeFolder(cwd).toDouble() }
    AsyncFunction("prompt") { session: String, text: String -> current().prompt(session, text).toDouble() }
    AsyncFunction("steer") { session: String, text: String -> current().steer(session, text).toDouble() }
    AsyncFunction("followUp") { session: String, text: String -> current().followUp(session, text).toDouble() }
    AsyncFunction("abort") { session: String -> current().abort(session).toDouble() }
    AsyncFunction("stop") { session: String -> current().stop(session).toDouble() }
    AsyncFunction("setModel") { session: String, model: String -> current().setModel(session, model).toDouble() }
    AsyncFunction("setModelWithEffort") { session: String, model: String, effort: String? ->
      current().setModelWithEffort(session, model, effort).toDouble()
    }
    AsyncFunction("setMode") { session: String, permission: String?, interaction: String? ->
      current().setMode(session, permission?.let(Decode::permission), interaction?.let(Decode::interaction)).toDouble()
    }
    AsyncFunction("compact") { session: String, text: String -> current().compact(session, text).toDouble() }
    AsyncFunction("answer") { session: String, askId: String, answer: Map<String, Any?> ->
      current().answer(session, askId, Decode.answer(answer)).toDouble()
    }
    AsyncFunction("organizeSession") { session: String, action: Map<String, Any?> ->
      current().organizeSession(session, Decode.organize(action)).toDouble()
    }
    AsyncFunction("listProviders") { current().listProviders().toDouble() }
    AsyncFunction("removeWorktree") { path: String, force: Boolean -> current().removeWorktree(path, force).toDouble() }
    AsyncFunction("gitDiff") { cwd: String, scope: String, base: String? ->
      current().gitDiff(cwd, Decode.scope(scope), base).toDouble()
    }
    AsyncFunction("gitCommit") { cwd: String, message: String, paths: List<String>? ->
      current().gitCommit(cwd, message, paths).toDouble()
    }
    AsyncFunction("gitPush") { cwd: String -> current().gitPush(cwd).toDouble() }
    AsyncFunction("searchSessions") { query: String, cwd: String?, limit: Int? ->
      current().searchSessions(query, cwd, limit?.coerceIn(1, 100)?.toUInt()).toDouble()
    }
    AsyncFunction("aside") { session: String, text: String, model: String? -> current().aside(session, text, model).toDouble() }
    AsyncFunction("handoff") { session: String, goal: String?, model: String? -> current().handoff(session, goal, model).toDouble() }
    AsyncFunction("checkpointsList") { session: String -> current().checkpointsList(session).toDouble() }
    AsyncFunction("checkpointsDiff") { session: String, from: String, to: String? -> current().checkpointsDiff(session, from, to).toDouble() }
    AsyncFunction("checkpointsRestore") { session: String, turnId: String -> current().checkpointsRestore(session, turnId).toDouble() }
    AsyncFunction("pushRegister") { device: String, token: String, platform: String ->
      current().pushRegister(device, token, platform).toDouble()
    }

    AsyncFunction("pushUnregister") { device: String ->
      current().pushUnregister(device).toDouble()
    }
    AsyncFunction("mobileManifest") { platform: String ->
      current().mobileManifest(platform).toDouble()
    }
    AsyncFunction("mobileHealth") { version: String, status: String ->
      current().mobileHealth(version, status).toDouble()
    }
    // An op with no method of its own, such as the op of a product extension:
    // its params are the JSON text of an object, and its result comes as the
    // `custom` reply of its send.
    AsyncFunction("invokeOp") { op: String, paramsJson: String ->
      current().invokeOp(op, paramsJson).toDouble()
    }
    AsyncFunction("voiceTranscribe") { audioBase64: String, options: Map<String, Any?> ->
      current().voiceTranscribe(audioBase64, Decode.transcribe(options)).toDouble()
    }
  }

  /** The connection of the module; a call with none throws, and nothing goes on the wire. */
  private fun current(): Connection =
    synchronized(lock) { connection } ?: throw CodedException("NotConnected", "the connection is not open", null)

  /** Swaps the connection, and stops the old one off the lock: its close waits for its network thread. */
  private fun replace(next: Connection?) {
    val old = synchronized(lock) {
      val previous = connection
      connection = next
      previous
    }
    old?.destroy()
  }

  internal fun emit(snapshot: Snapshot) {
    @Suppress("UNCHECKED_CAST")
    sendEvent("onSnapshot", Encode.value(snapshot) as Map<String, Any?>)
  }
}

/** The listener of the network thread: it sends each snapshot to JS. */
private class Forwarder(private val module: HelyxFfiModule) : NetListener {
  override fun onSnapshot(snapshot: Snapshot) {
    module.emit(snapshot)
  }
}

/**
 * The states of the pairings, one entry for each name, in preferences that
 * a key of the Android Keystore encrypts. The bindings save the state at the
 * welcome of a pairing and load it to check that a new link does not take
 * the name of another server.
 */
private class KeystorePairing(context: Context) : PairingStorage {
  private val prefs: SharedPreferences = EncryptedSharedPreferences.create(
    context,
    "dev.helyx.mobile.pairing",
    MasterKey.Builder(context).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build(),
    EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
    EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
  )

  override fun save(state: ByteArray) {
    val name = try {
      JSONObject(String(state, Charsets.UTF_8)).getString("name")
    } catch (e: Exception) {
      throw NetException.Invalid("the pairing state has no name")
    }
    val ok = prefs.edit().putString("pairing.$name", Base64.encodeToString(state, Base64.NO_WRAP)).commit()
    if (!ok) throw NetException.Invalid("the pairing was not saved")
  }

  override fun load(name: String): ByteArray? =
    prefs.getString("pairing.$name", null)?.let { Base64.decode(it, Base64.NO_WRAP) }

  fun forget(name: String) {
    prefs.edit().remove("pairing.$name").apply()
  }
}

/**
 * The inputs of JS, as `src/lib/types.ts` writes them: a plain enum is its
 * lowerCamel case name, and an enum with fields is an object with `type`.
 */
private object Decode {
  private fun invalid(reason: String) = CodedException("Invalid", reason, null)

  fun port(value: Int): UShort {
    if (value !in 1..65_535) throw invalid("the port is not 1 to 65535")
    return value.toUShort()
  }

  fun routes(list: List<Map<String, Any?>>): List<Route> = list.map {
    val host = it["host"] as? String ?: throw invalid("a route needs a host")
    val port = (it["port"] as? Number)?.toInt() ?: throw invalid("a route needs a port")
    Route(host, port(port))
  }

  fun worktree(value: Map<String, Any?>): NewWorktree = NewWorktree(
    branch = value["branch"] as? String ?: throw invalid("a new worktree needs a branch"),
    base = value["base"] as? String,
    startFromOrigin = value["startFromOrigin"] as? Boolean ?: false,
  )

  fun permission(value: String): PermissionMode = when (value) {
    "supervised" -> PermissionMode.SUPERVISED
    "autoAcceptEdits" -> PermissionMode.AUTO_ACCEPT_EDITS
    "auto" -> PermissionMode.AUTO
    "fullAccess" -> PermissionMode.FULL_ACCESS
    else -> throw invalid("unknown permission mode $value")
  }

  fun interaction(value: String): InteractionMode = when (value) {
    "default" -> InteractionMode.DEFAULT
    "plan" -> InteractionMode.PLAN
    else -> throw invalid("unknown interaction mode $value")
  }

  fun scope(value: String): DiffScope = when (value) {
    "uncommitted" -> DiffScope.UNCOMMITTED
    "branch" -> DiffScope.BRANCH
    else -> throw invalid("unknown diff scope $value")
  }

  fun organize(value: Map<String, Any?>): OrganizeAction = when (value["type"]) {
    "pin" -> OrganizeAction.Pin
    "unpin" -> OrganizeAction.Unpin
    "snooze" -> OrganizeAction.Snooze((value["until"] as? Number)?.toLong()?.toULong() ?: throw invalid("a snooze needs a time"))
    "unsnooze" -> OrganizeAction.Unsnooze
    "settle" -> OrganizeAction.Settle
    "reopen" -> OrganizeAction.Reopen
    "archive" -> OrganizeAction.Archive
    "markRead" -> OrganizeAction.MarkRead((value["seq"] as? Number)?.toLong()?.toULong())
    else -> throw invalid("unknown organize action")
  }

  fun answer(value: Map<String, Any?>): AskAnswer = when (value["type"]) {
    "approval" -> AskAnswer.Approval(value["allow"] as? Boolean ?: false)
    "form" -> AskAnswer.Form(
      (value["items"] as? List<*>).orEmpty().map { item ->
        val map = item as? Map<*, *> ?: emptyMap<String, Any?>()
        FormAnswerItem((map["selected"] as? List<*>).orEmpty().filterIsInstance<String>(), map["other"] as? String)
      },
    )
    "secret" -> AskAnswer.Secret(value["value"] as? String ?: throw invalid("a secret needs a value"))
    "cancel" -> AskAnswer.Cancel
    else -> throw invalid("unknown answer")
  }

  fun transcribe(value: Map<String, Any?>) = Transcribe(
    mime = value["mime"] as? String,
    language = value["language"] as? String,
    draft = value["draft"] as? String,
    cleanupModel = value["cleanupModel"] as? String,
  )
}

/**
 * Encodes a UniFFI value for the bridge by reflection: a record is a map of
 * its fields, an enum class is its lowerCamel case name, a variant of a
 * sealed class is a map with `type` and its fields, and a u64 is a number.
 */
private object Encode {
  fun value(v: Any?): Any? = when (v) {
    null -> null
    is String, is Boolean, is Double, is Int -> v
    is Long -> v.toDouble()
    is ULong -> v.toDouble()
    is UInt -> v.toDouble()
    is UShort -> v.toInt()
    is ByteArray -> Base64.encodeToString(v, Base64.NO_WRAP)
    is List<*> -> v.map(::value)
    is Enum<*> -> lowerCamel(v.name)
    else -> record(v)
  }

  private fun record(v: Any): Map<String, Any?> {
    val out = linkedMapOf<String, Any?>()
    val type = v.javaClass
    // A variant of a sealed class (`WireReply.GitDiff`) carries its name as `type`.
    if (type.superclass?.let { it.isSealedKotlinClass() } == true) {
      out["type"] = type.simpleName.replaceFirstChar { it.lowercase() }
    }
    for (field in type.declaredFields) {
      if (Modifier.isStatic(field.modifiers) || field.isSynthetic) continue
      field.isAccessible = true
      out[field.name] = value(field.get(v))
    }
    return out
  }

  private fun Class<*>.isSealedKotlinClass(): Boolean =
    Modifier.isAbstract(modifiers) && name.startsWith("uniffi.") && declaredClasses.isNotEmpty()

  private fun lowerCamel(name: String): String =
    name.lowercase().split('_').mapIndexed { i, w -> if (i == 0) w else w.replaceFirstChar { it.uppercase() } }.joinToString("")
}
