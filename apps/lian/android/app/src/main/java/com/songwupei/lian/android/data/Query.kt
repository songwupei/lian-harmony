package com.songwupei.lian.android.data

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * 一条文档记录（对应 `doc_records` 的一行）。
 */
data class DocRow(
    val collection: String,
    val id: String,
    val createdAt: String,
    val updatedAt: String,
    val deleted: Int,
    val doc: String,
)

/**
 * MongoDB 风格查询在 Kotlin 侧的求值。
 *
 * 为什么不在 SQL 里用 `json_extract`：API 26 的 SQLite 不一定带 JSON1，
 * 而 `minSdk` 是 26。集合数据量通常几百到几千条，内存里求值足够快，
 * 也避免了不同系统版本 SQLite 行为不一致。
 */
object QueryEngine {
    private val FIELD_RE = Regex("^[A-Za-z_][A-Za-z0-9_]{0,63}$")

    private sealed interface Norm {
        val sqliteRank: Int
    }

    private object NormNull : Norm {
        override val sqliteRank = 0
    }

    private data class NormNum(val value: Double) : Norm {
        override val sqliteRank = 1
    }

    private data class NormStr(val value: String) : Norm {
        override val sqliteRank = 2
    }

    /** 查询求值用的候选行：解析一次文档，供多个条件复用。 */
    class Candidate(val row: DocRow, val doc: JsonObject)

    fun parseCandidate(row: DocRow): Candidate? = try {
        Candidate(row, LianJson.parseToJsonElement(row.doc) as? JsonObject ?: JsonObject(emptyMap()))
    } catch (_: Exception) {
        null
    }

    fun matches(candidate: Candidate, query: JsonObject?): Boolean {
        if (query == null || query.isEmpty()) return true
        return evalNode(candidate, query)
    }

    private fun evalNode(candidate: Candidate, node: JsonObject): Boolean {
        for ((key, value) in node) {
            when (key) {
                "\$and", "\$or" -> {
                    val arr = value as? JsonArray
                        ?: throw IllegalArgumentException("$key 需要一个数组")
                    if (arr.isEmpty()) continue
                    val parts = arr.map { item ->
                        val obj = item as? JsonObject
                            ?: throw IllegalArgumentException("$key 的每一项都必须是对象")
                        evalNode(candidate, obj)
                    }
                    val ok = if (key == "\$and") parts.all { it } else parts.any { it }
                    if (!ok) return false
                }

                else -> {
                    if (key.startsWith("$")) {
                        throw IllegalArgumentException("不支持的顶层运算符: $key")
                    }
                    if (!FIELD_RE.matches(key)) {
                        throw IllegalArgumentException("字段名非法（需匹配 ${FIELD_RE.pattern}）: $key")
                    }
                    if (!evalField(candidate, key, value)) return false
                }
            }
        }
        return true
    }

    private fun evalField(candidate: Candidate, field: String, expected: JsonElement): Boolean {
        val actual = fieldOf(candidate, field)
        if (expected is JsonObject) {
            return evalOperators(actual, expected)
        }
        if (expected is JsonNull) {
            return actual == null || actual is JsonNull
        }
        return equalsNorm(normalize(actual), normalize(expected))
    }

    private fun evalOperators(actual: JsonElement?, ops: JsonObject): Boolean {
        for ((op, raw) in ops) {
            when (op) {
                "\$gt", "\$gte", "\$lt", "\$lte" -> {
                    val cmp = compareNorm(normalize(actual), normalize(raw))
                    // SQL 里 NULL 参与比较结果是 NULL → 不匹配
                    if (actual == null || actual is JsonNull) return false
                    val ok = when (op) {
                        "\$gt" -> cmp > 0
                        "\$gte" -> cmp >= 0
                        "\$lt" -> cmp < 0
                        else -> cmp <= 0
                    }
                    if (!ok) return false
                }

                "\$ne" -> {
                    if (raw is JsonNull) {
                        if (actual == null || actual is JsonNull) return false
                    } else {
                        val same = actual != null && actual !is JsonNull &&
                            equalsNorm(normalize(actual), normalize(raw))
                        if (same) return false
                    }
                }

                "\$in" -> {
                    val arr = raw as? JsonArray
                        ?: throw IllegalArgumentException("\$in 需要一个数组")
                    if (arr.isEmpty()) return false
                    var hit = false
                    for (item in arr) {
                        // SQL 的 IN (NULL) 对任何值都是 NULL，不会命中
                        if (item is JsonNull) continue
                        if (actual != null && actual !is JsonNull &&
                            equalsNorm(normalize(actual), normalize(item))
                        ) {
                            hit = true
                            break
                        }
                    }
                    if (!hit) return false
                }

                "\$contains" -> {
                    val needle = (raw as? JsonPrimitive)?.takeIf { it.isString }?.content
                        ?: throw IllegalArgumentException("\$contains 需要字符串")
                    val hay = (actual as? JsonPrimitive)?.takeIf { it.isString }?.content
                        ?: return false
                    // SQLite LIKE 默认对 ASCII 大小写不敏感；容器里同样处理。
                    if (!hay.contains(needle, ignoreCase = true)) return false
                }

                else -> throw IllegalArgumentException("不支持的运算符: $op")
            }
        }
        return true
    }

    private fun fieldOf(candidate: Candidate, field: String): JsonElement? = when (field) {
        "_id" -> JsonPrimitive(candidate.row.id)
        "_created_at" -> JsonPrimitive(candidate.row.createdAt)
        "_updated_at" -> JsonPrimitive(candidate.row.updatedAt)
        "_deleted" -> JsonPrimitive(candidate.row.deleted)
        else -> candidate.doc[field]
    }

    private fun normalize(value: JsonElement?): Norm = when (value) {
        null, is JsonNull -> NormNull
        is JsonPrimitive -> {
            if (value.isString) {
                NormStr(value.content)
            } else {
                when (value.content) {
                    "true" -> NormNum(1.0)
                    "false" -> NormNum(0.0)
                    "null" -> NormNull
                    else -> NormNum(value.content.toDoubleOrNull() ?: Double.NaN)
                }
            }
        }

        is JsonArray, is JsonObject -> NormStr(value.toString())
    }

    private fun equalsNorm(a: Norm, b: Norm): Boolean {
        if (a is NormNull || b is NormNull) return a is NormNull && b is NormNull
        if (a is NormNum && b is NormNum) return a.value == b.value
        if (a is NormStr && b is NormStr) return a.value == b.value
        return false
    }

    private fun compareNorm(a: Norm, b: Norm): Int {
        if (a is NormNull || b is NormNull) {
            return a.sqliteRank.compareTo(b.sqliteRank)
        }
        if (a is NormNum && b is NormNum) return a.value.compareTo(b.value)
        if (a is NormStr && b is NormStr) return a.value.compareTo(b.value)
        // SQLite 的类型序：NULL < 数字 < 文本
        return a.sqliteRank.compareTo(b.sqliteRank)
    }

    fun sort(rows: List<Candidate>, sort: JsonObject?): List<Candidate> {
        if (sort == null || sort.isEmpty()) return rows
        val keys = sort.entries.toList()
        return rows.sortedWith { x, y ->
            for ((field, dirElement) in keys) {
                if (!FIELD_RE.matches(field)) {
                    throw IllegalArgumentException("排序字段名非法: $field")
                }
                val dir = (dirElement as? JsonPrimitive)?.content
                val desc = dir == "-1" || dir == "desc" || dir == "DESC"
                val cmp = compareNorm(normalize(fieldOf(x, field)), normalize(fieldOf(y, field)))
                if (cmp != 0) return@sortedWith if (desc) -cmp else cmp
            }
            0
        }
    }
}
