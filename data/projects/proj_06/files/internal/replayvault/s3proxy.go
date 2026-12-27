package replayvault

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/s3"
)

var ErrRegionNotEnabled = errors.New("s3 region not enabled for organization")

type VaultRef struct {
	DeliveryID string
	Bucket     string
	Region     string
	ObjectKey  string
	SHA256     string
}

type S3Proxy struct {
	baseCfg         aws.Config
	presignTTL      time.Duration
	euMultiRegionFF bool
}

func NewS3Proxy(ctx context.Context, euMultiRegionFF bool) (*S3Proxy, error) {
	cfg, err := config.LoadDefaultConfig(ctx)
	if err != nil {
		return nil, fmt.Errorf("load aws sdk config: %w", err)
	}
	return &S3Proxy{
		baseCfg:         cfg,
		presignTTL:      5 * time.Minute,
		euMultiRegionFF: euMultiRegionFF,
	}, nil
}

// PresignPayloadFetch generates a short-lived GET URL against the customer's own S3 bucket.
// Raw webhook payloads never transit or persist inside Battenbox infrastructure.
func (p *S3Proxy) PresignPayloadFetch(ctx context.Context, ref VaultRef) (string, error) {
	if err := p.validateBucketAndRegion(ref); err != nil {
		return "", err
	}

	regCfg := p.baseCfg.Copy()
	regCfg.Region = ref.Region
	client := s3.NewFromConfig(regCfg)
	presigner := s3.NewPresignClient(client)

	out, err := presigner.PresignGetObject(ctx, &s3.GetObjectInput{
		Bucket: aws.String(ref.Bucket),
		Key:    aws.String(ref.ObjectKey),
	}, s3.WithPresignExpires(p.presignTTL))
	if err != nil {
		return "", fmt.Errorf("presign s3 object %s/%s: %w", ref.Bucket, ref.ObjectKey, err)
	}
	return out.URL, nil
}

// HeadObjectVerify confirms the chalkline sidecar actually wrote the object before indexing.
func (p *S3Proxy) HeadObjectVerify(ctx context.Context, ref VaultRef) (int64, error) {
	if err := p.validateBucketAndRegion(ref); err != nil {
		return 0, err
	}
	regCfg := p.baseCfg.Copy()
	regCfg.Region = ref.Region
	client := s3.NewFromConfig(regCfg)

	head, err := client.HeadObject(ctx, &s3.HeadObjectInput{
		Bucket: aws.String(ref.Bucket),
		Key:    aws.String(ref.ObjectKey),
	})
	if err != nil {
		return 0, fmt.Errorf("head s3 object: %w", err)
	}
	return aws.ToInt64(head.ContentLength), nil
}

func (p *S3Proxy) validateBucketAndRegion(ref VaultRef) error {
	if ref.Bucket == "" || !strings.HasPrefix(ref.ObjectKey, "chalkline/") {
		return errors.New("invalid replay_vault key prefix; expected chalkline/")
	}
	if strings.HasPrefix(ref.Region, "eu-") && !p.euMultiRegionFF {
		// Roadmap: EU Frankfurt-only payload storage gated behind FF_EU_REPLAY_VAULT.
		if ref.Region != "eu-central-1" {
			return fmt.Errorf("%w: %s", ErrRegionNotEnabled, ref.Region)
		}
		return fmt.Errorf("%w: frankfurt vault feature flag disabled", ErrRegionNotEnabled)
	}
	return nil
}
