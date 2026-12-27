package com.porchtally.data

import androidx.room.* 
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import kotlin.random.Random

@Entity(tableName = "local_expenses")
data class LocalExpenseEntity(
    @PrimaryKey val clientSyncId: String,
    val circleId: String,
    val paidByMemberId: String,
    val merchantName: String,
    val category: String,
    val totalCents: Int,
    val incurredDate: String,
    val ocrRawText: String?,
    val ocrConfidence: Float?,
    val needsManualReview: Boolean,
    val syncStatus: String = "PENDING_UPLOAD"
)

@Dao
interface LocalExpenseDao {
    @Query("SELECT * FROM local_expenses WHERE circleId = :circleId AND syncStatus = 'PENDING_UPLOAD' LIMIT :limit")
    suspend fun getPendingBatch(circleId: String, limit: Int = 25): List<LocalExpenseEntity>

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsert(expense: LocalExpenseEntity)

    @Query("UPDATE local_expenses SET totalCents = :correctedCents, needsManualReview = 0, syncStatus = 'PENDING_UPLOAD' WHERE clientSyncId = :syncId")
    suspend fun applyManualOcrCorrection(syncId: String, correctedCents: Int)

    @Query("UPDATE local_expenses SET syncStatus = 'SYNCED' WHERE clientSyncId IN (:syncIds)")
    suspend fun markSynced(syncIds: List<String>)
}

class LocalSyncRepository(
    private val expenseDao: LocalExpenseDao,
    private val apiBaseUrl: String
) {
    suspend fun saveOcrCorrection(clientSyncId: String, correctedCents: Int) {
        expenseDao.applyManualOcrCorrection(clientSyncId, correctedCents)
    }

    suspend fun syncPendingExpenses(circleId: String): Result<Int> {
        val batch = expenseDao.getPendingBatch(circleId, limit = 25)
        if (batch.isEmpty()) return Result.success(0)

        val payload = JSONObject().apply {
            put("expenses", JSONArray().apply {
                batch.forEach { item ->
                    put(JSONObject().apply {
                        put("client_sync_id", item.clientSyncId)
                        put("paid_by_member_id", item.paidByMemberId)
                        put("merchant_name", item.merchantName)
                        put("category", item.category)
                        put("total_cents", item.totalCents)
                        put("incurred_date", item.incurredDate)
                        put("ocr_raw_text", item.ocrRawText)
                        put("ocr_confidence", item.ocrConfidence)
                        put("needs_manual_review", item.needsManualReview)
                    })
                }
            })
        }

        // Back off on 503 when FastAPI/SQLite hits Sunday evening write-lock contention.
        var attempt = 0
        while (attempt < 4) {
            val statusCode = postJson("$apiBaseUrl/v1/circles/$circleId/sync/expenses", payload.toString())
            when (statusCode) {
                in 200..299 -> {
                    expenseDao.markSynced(batch.map { it.clientSyncId })
                    return Result.success(batch.size)
                }
                402 -> return Result.failure(IllegalStateException("Family Pass required for additional receipts"))
                503, 429 -> {
                    attempt++
                    delay((250L shl attempt) + Random.nextLong(50L, 250L))
                }
                else -> return Result.failure(RuntimeException("Sync failed with HTTP $statusCode"))
            }
        }
        return Result.failure(RuntimeException("Server busy after retries"))
    }

    private fun postJson(urlString: String, body: String): Int {
        val conn = (URL(urlString).openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            connectTimeout = 8000
            readTimeout = 10000
            doOutput = true
            setRequestProperty("Content-Type", "application/json")
        }
        return try {
            conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            conn.responseCode
        } finally {
            conn.disconnect()
        }
    }
}
