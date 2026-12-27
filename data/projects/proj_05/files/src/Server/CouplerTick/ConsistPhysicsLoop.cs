using System;
using System.Collections.Generic;
using LiteNetLib;
using Shared.Protocol;

namespace CouplerTick.Simulation
{
    public sealed class ConsistPhysicsLoop
    {
        public const float FixedDeltaTime = 1f / 60f;
        private const double Gravity = 9.80665;
        private const double GuestCabIdleTimeoutSec = 90.0;

        private readonly Dictionary<int, ConsistState> _consists = new();
        private readonly bool _asyncRelayShiftEnabled;
        private double _accumulator;

        public ConsistPhysicsLoop(bool asyncRelayShiftEnabled = false)
        {
            _asyncRelayShiftEnabled = asyncRelayShiftEnabled;
        }

        public void RegisterConsist(ConsistState consist) => _consists[consist.ConsistId] = consist;

        public void Advance(double frameDeltaSec, double utcNowSec, Func<int, double> getBlockGradePercent)
        {
            _accumulator = Math.Min(_accumulator + frameDeltaSec, 0.25);
            while (_accumulator >= FixedDeltaTime)
            {
                StepFixed(utcNowSec, getBlockGradePercent);
                _accumulator -= FixedDeltaTime;
            }
        }

        private void StepFixed(double utcNowSec, Func<int, double> getBlockGradePercent)
        {
            foreach (var consist in _consists.Values)
            {
                if (_asyncRelayShiftEnabled && consist.IsRelayParked)
                {
                    // Parked mid-route for asynchronous relay-shift handoff; hold trainline air and skip integration.
                    continue;
                }

                ReclaimOrphanedGuestCab(consist, utcNowSec);
                IntegrateConsist(consist, getBlockGradePercent(consist.LeadBlockId));
            }
        }

        private static void ReclaimOrphanedGuestCab(ConsistState consist, double utcNowSec)
        {
            // Workaround: free guest-pass engineers frequently close the client mid-run without releasing the cab.
            if (consist.AssignedPeerId < 0 || consist.IsAssignedToCharterHost)
                return;

            if (utcNowSec - consist.LastEngineerInputUtcSec <= GuestCabIdleTimeoutSec)
                return;

            consist.ThrottleNotch = 0;
            consist.TrainBrakeApplication = Math.Max(consist.TrainBrakeApplication, 0.65f);
            consist.AssignedPeerId = -1;
            consist.IsOrphanedOnMainline = true;
        }

        private static void IntegrateConsist(ConsistState consist, double gradePercent)
        {
            double totalMassKg = consist.LocomotiveMassKg + consist.TrailingTonnageKg;
            double tractiveNewtons = consist.ThrottleNotch > 0
                ? (consist.MaxTractiveEffortKn * 1000.0) * (consist.ThrottleNotch / 8.0)
                : 0.0;

            double speedMps = consist.VelocityMps;
            double speedKph = Math.Abs(speedMps) * 3.6;

            // Modified Davis rolling resistance (N)
            double davisResistanceN = (1.3 + 0.018 * speedKph + 0.00035 * speedKph * speedKph) * (totalMassKg / 1000.0) * 9.81;
            double gradeAngleRad = Math.Atan(gradePercent / 100.0);
            double gradeForceN = totalMassKg * Gravity * Math.Sin(gradeAngleRad);

            double brakeRatio = Math.Clamp(consist.TrainBrakeApplication + consist.IndependentBrake * 0.35f, 0f, 1.2f);
            double brakeForceN = totalMassKg * 1.15 * brakeRatio;

            double direction = speedMps >= 0 ? 1.0 : -1.0;
            double netForceN = tractiveNewtons - gradeForceN - (davisResistanceN * direction);

            if (Math.Abs(speedMps) > 0.02)
            {
                netForceN -= brakeForceN * direction;
            }
            else if (Math.Abs(netForceN) <= brakeForceN)
            {
                consist.VelocityMps = 0.0;
                return;
            }

            double accel = netForceN / totalMassKg;
            consist.VelocityMps += accel * FixedDeltaTime;
            consist.LeadChainageMeters += consist.VelocityMps * FixedDeltaTime;
        }

        public void ParkForAsyncRelay(int consistId, int engineerUserId)
        {
            if (!_asyncRelayShiftEnabled)
                throw new NotSupportedException("Async relay-shift mode is disabled for this charter.");

            if (_consists.TryGetValue(consistId, out var consist))
            {
                consist.ThrottleNotch = 0;
                consist.TrainBrakeApplication = 1.0f;
                consist.AssignedPeerId = -1;
                consist.IsRelayParked = true;
                consist.LastRelayEngineerId = engineerUserId;
            }
        }
    }

    public sealed class ConsistState
    {
        public int ConsistId { get; init; }
        public int LeadBlockId { get; set; }
        public int AssignedPeerId { get; set; } = -1;
        public bool IsAssignedToCharterHost { get; set; }
        public bool IsOrphanedOnMainline { get; set; }
        public bool IsRelayParked { get; set; }
        public int LastRelayEngineerId { get; set; }
        public double LastEngineerInputUtcSec { get; set; }
        public double LocomotiveMassKg { get; init; }
        public double TrailingTonnageKg { get; init; }
        public double MaxTractiveEffortKn { get; init; }
        public int ThrottleNotch { get; set; }
        public float TrainBrakeApplication { get; set; }
        public float IndependentBrake { get; set; }
        public double VelocityMps { get; set; }
        public double LeadChainageMeters { get; set; }
    }
}
