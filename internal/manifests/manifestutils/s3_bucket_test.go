package manifestutils

import (
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
)

func TestIsValidS3BucketName(t *testing.T) {
	tests := []struct {
		name   string
		bucket string
		valid  bool
	}{
		{name: "minimum length", bucket: "abc", valid: true},
		{name: "maximum length", bucket: strings.Repeat("a", 63), valid: true},
		{name: "hyphens and digits", bucket: "tracing-chainsaw-awscco-tempo-1234", valid: true},
		{name: "periods", bucket: "test.bucket.example", valid: true},

		// Names which would widen an IAM policy the bucket is interpolated into.
		{name: "wildcard", bucket: "*"},
		{name: "wildcard suffix", bucket: "tracing-*"},
		{name: "single character wildcard", bucket: "tracing-?"},
		{name: "policy variable", bucket: "${aws:username}"},
		{name: "path separator", bucket: "test-bucket/prefix"},

		// Names S3 itself rejects.
		{name: "empty", bucket: ""},
		{name: "too short", bucket: "ab"},
		{name: "too long", bucket: strings.Repeat("a", 64)},
		{name: "uppercase", bucket: "TestBucket"},
		{name: "underscore", bucket: "test_bucket"},
		{name: "space", bucket: "test bucket"},
		{name: "leading hyphen", bucket: "-test-bucket"},
		{name: "trailing hyphen", bucket: "test-bucket-"},
		{name: "leading period", bucket: ".test-bucket"},
		{name: "adjacent periods", bucket: "test..bucket"},
		{name: "ip address", bucket: "192.168.0.1"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			assert.Equal(t, tt.valid, IsValidS3BucketName(tt.bucket))
		})
	}
}
