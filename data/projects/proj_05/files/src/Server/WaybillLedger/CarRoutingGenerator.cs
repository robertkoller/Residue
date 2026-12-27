using System;
using System.Collections.Generic;
using System.Threading.Tasks;
using Npgsql;

namespace WaybillLedger.Routing
{
    public sealed record IndustrySiding(Guid Id, string IndustryName, string[] AcceptedAarTypes, int CarCapacity, string CommodityCode);
    public sealed record GeneratedWaybill(Guid SessionId, string ReportingMark, string AarType, string CommodityCode, Guid OriginSidingId, Guid DestinationSidingId, long CutoffFastClockMs);

    public sealed class CarRoutingGenerator
    {
        private readonly NpgsqlDataSource _db;
        private readonly bool _enableJmriPanelImport;
        private readonly Random _rng = new();

        public CarRoutingGenerator(NpgsqlDataSource db, bool enableJmriPanelImport = false)
        {
            _db = db;
            _enableJmriPanelImport = enableJmriPanelImport;
        }

        public async Task<IReadOnlyList<GeneratedWaybill>> GenerateSessionWaybillsAsync(
            Guid sessionId,
            Guid layoutId,
            Guid clubCharterId,
            long sessionStartFastClockMs,
            int targetCarCount)
        {
            var sidings = await LoadSidingsAsync(layoutId);
            if (sidings.Count < 2)
                throw new InvalidOperationException("Layout requires at least two industry sidings to route freight.");

            var reportingMarks = await LoadCharterRollingStockMarksAsync(clubCharterId);
            var waybills = new List<GeneratedWaybill>(targetCarCount);

            for (int i = 0; i < targetCarCount; i++)
            {
                var dest = sidings[_rng.Next(sidings.Count)];
                var origin = sidings[_rng.Next(sidings.Count)];
                if (origin.Id == dest.Id)
                    origin = sidings[(sidings.IndexOf(dest) + 1) % sidings.Count];

                string aarType = dest.AcceptedAarTypes.Length > 0
                    ? dest.AcceptedAarTypes[_rng.Next(dest.AcceptedAarTypes.Length)]
                    : "XM";
                string prefix = reportingMarks[_rng.Next(reportingMarks.Count)];
                string carMark = $"{prefix} {_rng.Next(10000, 99999)}";
                long cutoffMs = sessionStartFastClockMs + (_rng.Next(2, 8) * 3_600_000L);

                waybills.Add(new GeneratedWaybill(sessionId, carMark, aarType, dest.CommodityCode, origin.Id, dest.Id, cutoffMs));
            }

            await PersistWaybillsAsync(waybills);
            return waybills;
        }

        // Roadmap stub: convert hobbyist JMRI PanelPro XML <blocks> into playable industry sidings.
        public Task<int> ImportJmriPanelSidingsAsync(Guid layoutId, string jmriXmlPayload)
        {
            if (!_enableJmriPanelImport)
                throw new NotSupportedException("Feature flag ENABLE_JMRI_PANEL_IMPORT is off for this charter.");

            // TODO: parse <layout-config><turnouts> and <blocks> userName attributes into industry_sidings rows.
            throw new NotImplementedException("JMRI XML topology importer is scheduled for Q3 milestone.");
        }

        private async Task<List<IndustrySiding>> LoadSidingsAsync(Guid layoutId)
        {
            const string sql = """
                SELECT id, industry_name, accepted_aar_types, car_capacity, commodity_code
                FROM industry_sidings
                WHERE layout_id = @layoutId
                ORDER BY industry_name
                """;

            await using var cmd = _db.CreateCommand(sql);
            cmd.Parameters.AddWithValue("layoutId", layoutId);
            await using var reader = await cmd.ExecuteReaderAsync();

            var list = new List<IndustrySiding>();
            while (await reader.ReadAsync())
            {
                list.Add(new IndustrySiding(
                    reader.GetGuid(0),
                    reader.GetString(1),
                    reader.GetFieldValue<string[]>(2),
                    reader.GetInt32(3),
                    reader.GetString(4)));
            }
            return list;
        }

        private async Task<List<string>> LoadCharterRollingStockMarksAsync(Guid clubCharterId)
        {
            const string sql = """
                SELECT p.reporting_marks
                FROM rolling_stock_packs p
                JOIN club_charters c ON p.id = ANY(c.unlocked_pack_ids)
                WHERE c.id = @charterId
                """;

            await using var cmd = _db.CreateCommand(sql);
            cmd.Parameters.AddWithValue("charterId", clubCharterId);
            await using var reader = await cmd.ExecuteReaderAsync();

            var marks = new List<string> { "CBX", "UP", "BNSF" };
            while (await reader.ReadAsync())
            {
                marks.AddRange(reader.GetFieldValue<string[]>(0));
            }
            return marks;
        }

        private async Task PersistWaybillsAsync(IEnumerable<GeneratedWaybill> waybills)
        {
            const string sql = """
                INSERT INTO waybills (session_id, car_reporting_mark, aar_type, commodity_code, origin_siding_id, destination_siding_id, cutoff_fast_clock_ms, status)
                VALUES (@sid, @mark, @aar, @comm, @orig, @dest, @cutoff, 'ACTIVE')
                """;

            await using var conn = await _db.OpenConnectionAsync();
            await using var tx = await conn.BeginTransactionAsync();
            foreach (var w in waybills)
            {
                await using var cmd = new NpgsqlCommand(sql, conn, tx);
                cmd.Parameters.AddWithValue("sid", w.SessionId);
                cmd.Parameters.AddWithValue("mark", w.ReportingMark);
                cmd.Parameters.AddWithValue("aar", w.AarType);
                cmd.Parameters.AddWithValue("comm", w.CommodityCode);
                cmd.Parameters.AddWithValue("orig", w.OriginSidingId);
                cmd.Parameters.AddWithValue("dest", w.DestinationSidingId);
                cmd.Parameters.AddWithValue("cutoff", w.CutoffFastClockMs);
                await cmd.ExecuteNonQueryAsync();
            }
            await tx.CommitAsync();
        }
    }
}
