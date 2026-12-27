using System;
using System.Threading.Tasks;
using StackExchange.Redis;

namespace DispatcherHub.Timing
{
    public readonly record struct FastClockSnapshot(long Epoch, double Ratio, bool IsPaused, long SimTimeMs, long AnchorUtcMs);

    public interface IYardmasterArchiveWriter
    {
        Task AppendEventAsync(Guid sessionId, string eventType, string payloadJson);
    }

    public sealed class FastClockAuthority
    {
        private readonly IDatabase _redis;
        private readonly ISubscriber _pubsub;
        private readonly IYardmasterArchiveWriter _archive;

        public FastClockAuthority(IConnectionMultiplexer mux, IYardmasterArchiveWriter archive)
        {
            _redis = mux.GetDatabase();
            _pubsub = mux.GetSubscriber();
            _archive = archive;
        }

        private static string ClockKey(Guid sessionId) => $"cb:session:{sessionId:N}:fastclock";
        private static string EventChannel(Guid sessionId) => $"cb:session:{sessionId:N}:clock_events";

        public async Task InitializeAsync(Guid sessionId, double ratio, long initialSimTimeMs)
        {
            long nowUtc = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var entries = new HashEntry[]
            {
                new("epoch", 1),
                new("ratio", ratio),
                new("paused", 0),
                new("sim_ms", initialSimTimeMs),
                new("anchor_utc_ms", nowUtc)
            };
            await _redis.HashSetAsync(ClockKey(sessionId), entries);
            await _archive.AppendEventAsync(sessionId, "FASTCLOCK_INIT", $"{{\"ratio\":{ratio},\"sim_ms\":{initialSimTimeMs}}}");
        }

        public async Task<FastClockSnapshot> SetPausedAsync(Guid sessionId, bool pause, string dispatcherCallsign)
        {
            // Workaround: compute exact sim_ms before incrementing epoch so LiteNetLib tick loops
            // and AI local freight timers do not drift against Redis TTLs during dispatcher pauses.
            var current = await GetSnapshotAsync(sessionId);
            long nowUtc = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            long frozenSimMs = ComputeSimTimeMs(current, nowUtc);
            long nextEpoch = current.Epoch + 1;

            var tran = _redis.CreateTransaction();
            _ = tran.HashSetAsync(ClockKey(sessionId), new HashEntry[]
            {
                new("epoch", nextEpoch),
                new("paused", pause ? 1 : 0),
                new("sim_ms", frozenSimMs),
                new("anchor_utc_ms", nowUtc)
            });
            bool committed = await tran.ExecuteAsync();
            if (!committed)
                throw new InvalidOperationException("FastClock epoch race detected; retry pause toggle.");

            var updated = new FastClockSnapshot(nextEpoch, current.Ratio, pause, frozenSimMs, nowUtc);
            await _pubsub.PublishAsync(RedisChannel.Literal(EventChannel(sessionId)), $"{nextEpoch}:{(pause ? 1 : 0)}:{frozenSimMs}");
            await _archive.AppendEventAsync(sessionId, pause ? "FASTCLOCK_PAUSE" : "FASTCLOCK_RESUME",
                $"{{\"epoch\":{nextEpoch},\"sim_ms\":{frozenSimMs},\"by\":\"{dispatcherCallsign}\"}}");

            return updated;
        }

        public async Task<FastClockSnapshot> GetSnapshotAsync(Guid sessionId)
        {
            var hash = await _redis.HashGetAllAsync(ClockKey(sessionId));
            if (hash.Length == 0)
                throw new InvalidOperationException($"No fast-clock state found for session {sessionId}");

            long epoch = 0, simMs = 0, anchorUtc = 0;
            double ratio = 4.0;
            bool paused = false;

            foreach (var entry in hash)
            {
                switch (entry.Name.ToString())
                {
                    case "epoch": epoch = (long)entry.Value; break;
                    case "ratio": ratio = (double)entry.Value; break;
                    case "paused": paused = (int)entry.Value == 1; break;
                    case "sim_ms": simMs = (long)entry.Value; break;
                    case "anchor_utc_ms": anchorUtc = (long)entry.Value; break;
                }
            }

            return new FastClockSnapshot(epoch, ratio, paused, simMs, anchorUtc);
        }

        public static long ComputeSimTimeMs(FastClockSnapshot snap, long utcNowMs)
        {
            if (snap.IsPaused)
                return snap.SimTimeMs;

            long elapsedRealMs = Math.Max(0L, utcNowMs - snap.AnchorUtcMs);
            return snap.SimTimeMs + (long)(elapsedRealMs * snap.Ratio);
        }
    }
}
