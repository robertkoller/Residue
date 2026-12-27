using System;
using LiteNetLib.Utils;

namespace Shared.Protocol
{
    [Flags]
    public enum WarrantFlags : ushort
    {
        None = 0,
        ClearMainline = 1 << 0,
        HoldMainAtLastSwitch = 1 << 1,
        ProtectAgainstExtra = 1 << 2,
        Voided = 1 << 3,
        AsyncRelayParked = 1 << 4
    }

    public struct TrackWarrantPacket : INetSerializable
    {
        private const int MaxCallsignLength = 32;

        public Guid SessionId;
        public int WarrantNumber;
        public byte Revision;
        public int ConsistId;
        public int FromBlockId;
        public int ToBlockId;
        public int HoldSwitchId;
        public long IssuedFastClockMs;
        public WarrantFlags Flags;
        public string DispatcherCallsign;

        public void Serialize(NetDataWriter writer)
        {
            writer.PutBytesWithLength(SessionId.ToByteArray());
            writer.Put(WarrantNumber);
            writer.Put(Revision);
            writer.Put(ConsistId);
            writer.Put(FromBlockId);
            writer.Put(ToBlockId);
            writer.Put(HoldSwitchId);
            writer.Put(IssuedFastClockMs);
            writer.Put((ushort)Flags);
            writer.Put(DispatcherCallsign ?? string.Empty, MaxCallsignLength);
        }

        public void Deserialize(NetDataReader reader)
        {
            byte[] guidBytes = reader.GetBytesWithLength();
            SessionId = guidBytes.Length == 16 ? new Guid(guidBytes) : Guid.Empty;
            WarrantNumber = reader.GetInt();
            Revision = reader.GetByte();
            ConsistId = reader.GetInt();
            FromBlockId = reader.GetInt();
            ToBlockId = reader.GetInt();
            HoldSwitchId = reader.GetInt();
            IssuedFastClockMs = reader.GetLong();
            Flags = (WarrantFlags)reader.GetUShort();
            DispatcherCallsign = reader.GetString(MaxCallsignLength);
        }

        public bool IsValidAuthorityForBlock(int blockId)
        {
            if (Flags.HasFlag(WarrantFlags.Voided))
                return false;

            int minBlock = Math.Min(FromBlockId, ToBlockId);
            int maxBlock = Math.Max(FromBlockId, ToBlockId);
            return blockId >= minBlock && blockId <= maxBlock;
        }
    }
}
