using System;
using System.Collections.Generic;
using LiteNetLib;
using LiteNetLib.Utils;
using Shared.Protocol;

namespace SignalBoxRelay.Interlocking
{
    public enum SwitchPosition : byte { Normal = 0, Reverse = 1 }
    public enum SignalAspect : byte { Stop = 0, Approach = 1, Clear = 2 }

    public sealed class TrackBlockState
    {
        public int BlockId { get; init; }
        public bool IsOccupied { get; set; }
        public int? ActiveWarrantNumber { get; set; }
        public SignalAspect EntrySignal { get; set; } = SignalAspect.Stop;
    }

    public sealed class SwitchState
    {
        public int SwitchId { get; init; }
        public int HostBlockId { get; init; }
        public SwitchPosition Position { get; set; }
        public bool IsPowerOperated { get; init; }
        public bool IsDirty { get; set; }
    }

    public sealed class InterlockingStateSync
    {
        private const byte InterlockingChannel = 1;
        private readonly Dictionary<int, TrackBlockState> _blocks = new();
        private readonly Dictionary<int, SwitchState> _switches = new();
        private readonly Dictionary<int, TrackWarrantPacket> _activeWarrants = new();
        private readonly NetDataWriter _writer = new();
        private readonly bool _vhfRadioEnabled;

        public InterlockingStateSync(bool vhfRadioEnabled = false)
        {
            _vhfRadioEnabled = vhfRadioEnabled;
        }

        public void RegisterBlock(TrackBlockState block) => _blocks[block.BlockId] = block;
        public void RegisterSwitch(SwitchState sw) => _switches[sw.SwitchId] = sw;

        public void ApplyWarrant(TrackWarrantPacket warrant)
        {
            if (warrant.Flags.HasFlag(WarrantFlags.Voided))
            {
                _activeWarrants.Remove(warrant.WarrantNumber);
                return;
            }
            _activeWarrants[warrant.WarrantNumber] = warrant;
        }

        public bool TryThrowSwitch(int switchId, SwitchPosition target, int? warrantNumber)
        {
            if (!_switches.TryGetValue(switchId, out var sw))
                return false;

            // Electric lock protection: never throw a turnout under an occupied track circuit.
            if (_blocks.TryGetValue(sw.HostBlockId, out var block) && block.IsOccupied)
                return false;

            if (sw.IsPowerOperated)
            {
                if (!warrantNumber.HasValue || !_activeWarrants.ContainsKey(warrantNumber.Value))
                    return false;
            }

            if (sw.Position != target)
            {
                sw.Position = target;
                sw.IsDirty = true;
            }
            return true;
        }

        public void BroadcastDirtyState(NetManager net)
        {
            int dirtyCount = 0;
            foreach (var sw in _switches.Values)
            {
                if (sw.IsDirty) dirtyCount++;
            }
            if (dirtyCount == 0) return;

            _writer.Reset();
            _writer.Put((byte)0x42); // Interlocking delta opcode
            _writer.Put((ushort)dirtyCount);
            foreach (var sw in _switches.Values)
            {
                if (!sw.IsDirty) continue;
                _writer.Put(sw.SwitchId);
                _writer.Put((byte)sw.Position);
                sw.IsDirty = false;
            }

            net.SendToAll(_writer, InterlockingChannel, DeliveryMethod.ReliableOrdered);
        }

        public float ComputeVhfAttenuation(double txChainageM, double rxChainageM, bool isDispatcherOverride)
        {
            if (!_vhfRadioEnabled) return 1.0f;
            if (isDispatcherOverride) return 1.0f; // Dispatcher priority always punches through

            // TODO: incorporate terrain tunnel mask from layout blocks
            double distKm = Math.Abs(txChainageM - rxChainageM) / 1000.0;
            return (float)Math.Clamp(1.0 - (distKm / 18.0), 0.05, 1.0);
        }
    }
}
