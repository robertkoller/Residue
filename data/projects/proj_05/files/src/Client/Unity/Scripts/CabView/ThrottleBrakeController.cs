using System;
using LiteNetLib;
using LiteNetLib.Utils;
using UnityEngine;

namespace CouplerAndBell.Client.CabView
{
    public sealed class ThrottleBrakeController : MonoBehaviour
    {
        [Header("Consist Visuals")]
        [SerializeField] private Transform[] carTransforms = Array.Empty<Transform>();
        [SerializeField] private float nominalCarSpacingMeters = 16.4f;

        [Header("Session Role")]
        [SerializeField] private bool isGuestObserverOnly;

        private NetPeer _serverPeer;
        private readonly NetDataWriter _writer = new();
        private int _throttleNotch;
        private float _trainBrake;
        private float _independentBrake;
        private double _predictedLeadChainageM;
        private float _serverVelocityMps;
        private float _sendTimer;

        public void BindServerPeer(NetPeer peer, bool guestObserverOnly)
        {
            _serverPeer = peer;
            isGuestObserverOnly = guestObserverOnly;
        }

        private void Update()
        {
            if (isGuestObserverOnly)
                return;

            if (Input.GetKeyDown(KeyCode.D)) _throttleNotch = Mathf.Clamp(_throttleNotch + 1, 0, 8);
            if (Input.GetKeyDown(KeyCode.A)) _throttleNotch = Mathf.Clamp(_throttleNotch - 1, 0, 8);
            if (Input.GetKey(KeyCode.W)) _trainBrake = Mathf.Clamp01(_trainBrake + Time.deltaTime * 0.4f);
            if (Input.GetKey(KeyCode.S)) _trainBrake = Mathf.Clamp01(_trainBrake - Time.deltaTime * 0.4f);
            if (Input.GetKey(KeyCode.Q)) _independentBrake = Mathf.Clamp01(_independentBrake + Time.deltaTime * 0.5f);
            if (Input.GetKey(KeyCode.E)) _independentBrake = Mathf.Clamp01(_independentBrake - Time.deltaTime * 0.5f);

            _predictedLeadChainageM += _serverVelocityMps * Time.deltaTime;

            _sendTimer += Time.deltaTime;
            if (_sendTimer >= 0.05f && _serverPeer != null)
            {
                _sendTimer = 0f;
                SendCabCommand();
            }
        }

        public void OnServerConsistSnapshot(double serverLeadChainageM, float serverVelocityMps, double floatingOriginChainageM)
        {
            _serverVelocityMps = serverVelocityMps;

            // Workaround: blend double-precision chainage instead of raw Unity Vector3 coordinates
            // to prevent freight cars from visually telescoping on long 2.2% mountain grades.
            double drift = serverLeadChainageM - _predictedLeadChainageM;
            _predictedLeadChainageM += Math.Abs(drift) > 3.5 ? drift : drift * 0.25;

            ReconcileCarTransforms(floatingOriginChainageM);
        }

        private void ReconcileCarTransforms(double floatingOriginChainageM)
        {
            float localLeadZ = (float)(_predictedLeadChainageM - floatingOriginChainageM);
            for (int i = 0; i < carTransforms.Length; i++)
            {
                if (carTransforms[i] == null) continue;

                float targetZ = localLeadZ - (i * nominalCarSpacingMeters);
                Vector3 current = carTransforms[i].position;
                float smoothedZ = Mathf.Lerp(current.z, targetZ, 0.35f);

                if (i > 0 && carTransforms[i - 1] != null)
                {
                    float minGap = nominalCarSpacingMeters - 0.35f;
                    float maxGap = nominalCarSpacingMeters + 0.45f;
                    float prevZ = carTransforms[i - 1].position.z;
                    smoothedZ = Mathf.Clamp(smoothedZ, prevZ - maxGap, prevZ - minGap);
                }

                carTransforms[i].position = new Vector3(current.x, current.y, smoothedZ);
            }
        }

        private void SendCabCommand()
        {
            _writer.Reset();
            _writer.Put((byte)0x11); // CabControl opcode
            _writer.Put((byte)_throttleNotch);
            _writer.Put(_trainBrake);
            _writer.Put(_independentBrake);
            _serverPeer.Send(_writer, 0, DeliveryMethod.Sequenced);
        }
    }
}
