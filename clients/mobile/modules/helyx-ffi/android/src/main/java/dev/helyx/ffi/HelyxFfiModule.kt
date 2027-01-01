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
import uniffi.helyx_client_ffi.NetException
import uniffi.helyx_client_ffi.PairingStorage
import uniffi.helyx_client_ffi.Route
import uniffi.helyx_client_ffi.Tunnel
import uniffi.helyx_client_ffi.TunnelListener
import uniffi.helyx_client_ffi.pairingName
import uniffi.helyx_client_ffi.verifyEd25519

/**
 * Thin Expo module over the UniFFI `Tunnel` in `clients/rust/ffi`: owns one
 * transport tunnel at a time, forwards JSON-encoded `TunnelEvent`s via
 * `onEvent`, and stores paired credentials in EncryptedSharedPreferences
 * backed by the Android Keystore.
 */
class HelyxFfiModule : Module() {
  private val lock = Any()
  private var currentId: Int = 0
  private var tunnel: Tunnel? = null

  private val context: Context
    get() = appContext.reactContext ?: throw CodedException("NoContext", "the app context is gone", null)

  override fun definition() = ModuleDefinition {
    Name("HelyxFfi")
    Events("onEvent")

    OnDestroy { replace(null, null) }

    AsyncFunction("connectLocal") { connId: Int, address: String, port: Int, token: String, fallbacks: List<Map<String, Any?>> ->
      val routes = Decode.routes(fallbacks)
      val next = Tunnel.newLocal(address, Decode.port(port), token, routes, Forwarder(this@HelyxFfiModule, connId))
      replace(connId, next)
    }

    AsyncFunction("connectPair") { connId: Int, link: String, fallbacks: List<Map<String, Any?>> ->
      val name = pairingName(link)
      val routes = Decode.routes(fallbacks)
      val next = Tunnel.newPair(link, routes, KeystorePairing(context, KeystorePairing.linkPin(link)), Forwarder(this@HelyxFfiModule, connId))
      replace(connId, next)
      name
    }

    AsyncFunction("connectPaired") { connId: Int, name: String, fallbacks: List<Map<String, Any?>> ->
      val state = KeystorePairing(context).load(name)
        ?: throw CodedException("NoPairing", "the pairing $name has no saved state; pair again", null)
      val routes = Decode.routes(fallbacks)
      val next = Tunnel.newPaired(state, routes, Forwarder(this@HelyxFfiModule, connId))
      replace(connId, next)
    }

    AsyncFunction("disconnect") { connId: Int? ->
      disconnectMatching(connId)
    }

    AsyncFunction("forgetPairing") { name: String ->
      KeystorePairing(context).forget(name)
    }

    AsyncFunction("pairingName") { link: String ->
      pairingName(link)
    }

    AsyncFunction("pairingPin") { name: String ->
      KeystorePairing(context).statePin(name)
    }

    AsyncFunction("send") { connId: Int, epoch: Double, frames: List<String> ->
      if (epoch < 0) return@AsyncFunction
      activeTunnel(connId)?.send(epoch.toLong().toULong(), frames)
    }

    AsyncFunction("breakConnection") { connId: Int, epoch: Double, reason: String ->
      if (epoch < 0) return@AsyncFunction
      activeTunnel(connId)?.breakConnection(epoch.toLong().toULong(), reason)
    }

    AsyncFunction("becameActive") { connId: Int ->
      activeTunnel(connId)?.becameActive()
    }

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

    Function("verifyEd25519") { publicKey: String, message: String, signature: String ->
      verifyEd25519(publicKey, message, signature)
    }
  }

  private fun activeTunnel(connId: Int): Tunnel? =
    synchronized(lock) { if (currentId == connId) tunnel else null }

  private fun disconnectMatching(connId: Int?) {
    val old = synchronized(lock) {
      if (connId == null || currentId == connId) {
        val previous = tunnel
        tunnel = null
        currentId = 0
        previous
      } else {
        null
      }
    }
    old?.stop()
    old?.destroy()
  }

  private fun replace(connId: Int?, next: Tunnel?) {
    val old = synchronized(lock) {
      val previous = tunnel
      tunnel = next
      currentId = connId ?: 0
      previous
    }
    old?.stop()
    old?.destroy()
  }

  internal fun emit(connId: Int, eventJson: String) {
    sendEvent("onEvent", mapOf("connId" to connId, "json" to eventJson))
  }
}

private class Forwarder(private val module: HelyxFfiModule, private val connId: Int) : TunnelListener {
  override fun onEvent(eventJson: String) {
    module.emit(connId, eventJson)
  }
}

private class KeystorePairing(context: Context, private val slotPin: String? = null) : PairingStorage {
  private val prefs: SharedPreferences = EncryptedSharedPreferences.create(
    context,
    "dev.helyx.mobile.pairing",
    MasterKey.Builder(context).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build(),
    EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
    EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
  )

  override fun save(state: ByteArray) {
    val key = try {
      val obj = JSONObject(String(state, Charsets.UTF_8))
      val pin = obj.optString("pin", "")
      if (pin.isNotEmpty()) "pin.$pin" else obj.getString("name")
    } catch (e: Exception) {
      throw NetException.Invalid("the pairing state has no identity")
    }
    val ok = prefs.edit().putString("pairing.$key", Base64.encodeToString(state, Base64.NO_WRAP)).commit()
    if (!ok) throw NetException.Invalid("the pairing was not saved")
  }

  override fun load(name: String): ByteArray? {
    val key = if (!slotPin.isNullOrEmpty()) "pin.$slotPin" else name
    return prefs.getString("pairing.$key", null)?.let { Base64.decode(it, Base64.NO_WRAP) }
  }

  fun forget(id: String) {
    prefs.edit().remove("pairing.$id").apply()
  }

  fun statePin(id: String): String? {
    val data = load(id) ?: return null
    return try {
      JSONObject(String(data, Charsets.UTF_8)).optString("pin", "").ifEmpty { null }
    } catch (_: Exception) {
      null
    }
  }

  companion object {
    fun linkPin(link: String): String? {
      val prefix = "helyx-pair:1:"
      if (!link.startsWith(prefix)) return null
      return try {
        val raw = Base64.decode(link.substring(prefix.length), Base64.URL_SAFE or Base64.NO_PADDING)
        val pin = JSONObject(String(raw, Charsets.UTF_8)).optString("p", "")
        pin.ifEmpty { null }
      } catch (_: Exception) {
        null
      }
    }
  }
}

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
}
