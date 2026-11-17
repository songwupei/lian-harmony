package com.songwupei.lian.android.data

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatterBuilder
import java.util.Locale

/** 和鸿蒙共用同一套 JSON 语义；远端快照要求逐字节一致，所以编码器自己写。 */
val LianJson: Json = Json {
    ignoreUnknownKeys = true
    isLenient = true
}

private val ISO_MILLIS = DateTimeFormatterBuilder().appendInstant(3).toFormatter()

fun nowIso(): String = ISO_MILLIS.format(Instant.now().atZone(ZoneOffset.UTC))

fun parseObject(text: String): JsonObject {
    val element = LianJson.parseToJsonElement(text)
    require(element is JsonObject) { "载荷必须是一个 JSON 对象" }
    return element
}

fun optObject(obj: JsonObject?, key: String): JsonObject? = obj?.get(key) as? JsonObject

fun optString(obj: JsonObject?, key: String): String? =
    (obj?.get(key) as? JsonPrimitive)?.takeIf { it.isString }?.content

fun reqString(obj: JsonObject?, key: String): String =
    optString(obj, key) ?: throw IllegalArgumentException("缺少字符串字段: $key")

fun optInt(obj: JsonObject?, key: String, def: Int = 0): Int {
    val p = obj?.get(key) as? JsonPrimitive ?: return def
    if (p.isString) return p.content.toIntOrNull() ?: def
    return p.content.toDoubleOrNull()?.toInt() ?: def
}

fun optBool(obj: JsonObject?, key: String, def: Boolean = false): Boolean {
    val p = obj?.get(key) as? JsonPrimitive ?: return def
    if (p.isString) return p.content.toBooleanStrictOrNull() ?: def
    return p.content.toBooleanStrictOrNull() ?: def
}

/** JSON 字符串字面量 —— 与 SyncMerge.ts 的 jstr 逐字节一致：非 ASCII 原样输出。 */
fun jsonQuote(text: String): String {
    val sb = StringBuilder(text.length + 2)
    sb.append('"')
    for (ch in text) {
        when (ch) {
            '"' -> sb.append("\\\"")
            '\\' -> sb.append("\\\\")
            '\n' -> sb.append("\\n")
            '\r' -> sb.append("\\r")
            '\t' -> sb.append("\\t")
            else -> {
                if (ch.code < 0x20) {
                    sb.append("\\u").append(ch.code.toString(16).padStart(4, '0'))
                } else {
                    sb.append(ch)
                }
            }
        }
    }
    sb.append('"')
    return sb.toString()
}

/** 应用本体的内容指纹，逐位移植鸿蒙侧 CodeIdentity.ts。 */
fun contentHash(text: String): String {
    var a: Long = 0x811c9dc5L
    var b: Long = 0x9e3779b9L
    for (ch in text) {
        val c = ch.code.toLong()
        a = (a * 31 + c) and 0xFFFFFFFFL
        b = (b * 8191 + c * 7) and 0xFFFFFFFFL
    }
    return hex8(a) + hex8(b) + text.length.toString(16)
}

private fun hex8(n: Long): String = java.lang.Long.toHexString(n and 0xFFFFFFFFL).padStart(8, '0')

private var idCounter = 0

fun newId(): String {
    val time = System.currentTimeMillis().toString(36)
    idCounter = (idCounter + 1) % 1296
    val seq = idCounter.toString(36).padStart(2, '0')
    val rand = (Math.random() * 1679616).toInt().toString(36).padStart(4, '0')
    return "${time}_${seq}${rand}"
}

fun newAssetId(): String = "asset_${newId()}"

/** RFC 7396 合并补丁：对象递归合并，null 删除键，其他整体替换。 */
fun mergePatch(target: JsonElement?, patch: JsonElement): JsonElement {
    if (patch !is JsonObject) return patch
    val base = if (target is JsonObject) target else JsonObject(emptyMap())
    val out = LinkedHashMap<String, JsonElement>()
    out.putAll(base)
    for ((key, value) in patch) {
        if (value is JsonNull) {
            out.remove(key)
        } else {
            out[key] = mergePatch(out[key], value)
        }
    }
    return JsonObject(out)
}

/** 按 UTF-16 码元排序的键顺序——和 JS 的 Array.prototype.sort 默认行为一致。 */
fun sortedObject(element: JsonObject): JsonObject {
    val map = LinkedHashMap<String, JsonElement>()
    element.keys.sorted().forEach { map[it] = element[it]!! }
    return JsonObject(map)
}

fun jsonStringValue(value: JsonElement?): String? = when (value) {
    null, JsonNull -> null
    is JsonPrimitive -> if (value.isString) value.content else value.toString()
    else -> value.toString()
}

/** 把任意 JSON 值转成 meta 存的那一列字符串，语义同 MetaApi.set。 */
fun metaString(value: JsonElement?): String = when (value) {
    null -> ""
    is JsonPrimitive -> if (value.isString) value.content else value.content
    else -> value.toString()
}

fun humanSize(bytes: Long): String = when {
    bytes < 1024 -> "$bytes B"
    bytes < 1024 * 1024 -> "${Math.round(bytes / 1024.0)} KB"
    else -> String.format(Locale.US, "%.1f MB", bytes / 1048576.0)
}
