package com.porchtally.ui

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

data class UiExpense(
    val id: String,
    val merchantName: String,
    val category: String,
    val totalCents: Int,
    val incurredDate: String,
    val needsManualReview: Boolean
)

data class UiSettlement(
    val fromName: String,
    val toName: String,
    val amountCents: Int,
    val venmoUri: String
)

data class UiParentBill(
    val id: String,
    val vendorName: String,
    val typicalAmountCents: Int,
    val nextDueDate: String
)

@Composable
fun CircleLedgerScreen(
    parentName: String,
    billingMonth: String,
    isFamilyPass: Boolean,
    receiptsUsed: Int,
    expenses: List<UiExpense>,
    settlements: List<UiSettlement>,
    upcomingBills: List<UiParentBill>,
    onNudgeSiblings: () -> Unit,
    onVerifyOcrExpense: (String) -> Unit,
    onOpenVenmoUri: (String) -> Unit
) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("$parentName • $billingMonth") }
            )
        }
    ) { padding ->
        LazyColumn(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .padding(horizontal = 16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            if (!isFamilyPass && receiptsUsed >= 12) {
                item {
                    Card(colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.secondaryContainer)) {
                        Column(Modifier.padding(12.dp)) {
                            Text("Free tier: $receiptsUsed/15 monthly receipts used", fontWeight = FontWeight.SemiBold)
                            Text("Ask your care lead to activate the annual Family Pass (no per-sibling fees).")
                        }
                    }
                }
            }

            item {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("EvenUp Monthly Settlements", style = MaterialTheme.typography.titleMedium)
                    TextButton(onClick = onNudgeSiblings) { Text("Nudge Siblings") }
                }
            }

            items(settlements) { item ->
                Card(Modifier.fillMaxWidth()) {
                    Row(
                        Modifier.padding(12.dp).fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Column {
                            Text("${item.fromName} -> ${item.toName}", fontWeight = FontWeight.Medium)
                            Text(formatCents(item.amountCents), style = MaterialTheme.typography.bodyLarge)
                        }
                        if (item.venmoUri.isNotEmpty()) {
                            OutlinedButton(onClick = { onOpenVenmoUri(item.venmoUri) }) {
                                Text("Pay")
                            }
                        }
                    }
                }
            }

            item { Text("Upcoming Parent Bills", style = MaterialTheme.typography.titleMedium) }
            items(upcomingBills) { bill ->
                ListItem(
                    headlineContent = { Text(bill.vendorName) },
                    supportingContent = { Text("Due ${bill.nextDueDate}") },
                    trailingContent = { Text(formatCents(bill.typicalAmountCents)) }
                )
            }

            item { Text("Shared Expenses", style = MaterialTheme.typography.titleMedium) }
            items(expenses, key = { it.id }) { exp ->
                Card(Modifier.fillMaxWidth()) {
                    Row(
                        Modifier.padding(12.dp).fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Column(Modifier.weight(1f)) {
                            Text(exp.merchantName, fontWeight = FontWeight.Medium)
                            Text("${exp.category} • ${exp.incurredDate}", style = MaterialTheme.typography.bodySmall)
                        }
                        if (exp.needsManualReview) {
                            AssistChip(
                                onClick = { onVerifyOcrExpense(exp.id) },
                                label = { Text("Verify OCR") }
                            )
                            Spacer(Modifier.width(8.dp))
                        }
                        Text(formatCents(exp.totalCents), fontWeight = FontWeight.SemiBold)
                    }
                }
            }
        }
    }
}

private fun formatCents(cents: Int): String = "$${cents / 100}.${(cents % 100).toString().padStart(2, '0')}"
