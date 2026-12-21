package manifestutils

import (
	"net"
	"regexp"
	"strings"
)

// s3BucketNameRegex matches the AWS S3 bucket naming rules: 3 to 63 characters, lowercase
// letters, digits, dots and hyphens only, starting and ending with a letter or a digit.
var s3BucketNameRegex = regexp.MustCompile(`^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$`)

// IsValidS3BucketName reports whether the name follows the AWS S3 bucket naming rules.
//
// Besides rejecting names S3 would not accept, this guarantees the name cannot widen an IAM
// policy it is interpolated into: a name such as "*" or "?" would turn the resource ARN of the
// CredentialsRequest of the token-cco credential mode into a wildcard covering every bucket of
// the AWS account.
//
// The prefixes and suffixes AWS reserves for its own services (xn--, sthree-, -s3alias, --ol-s3,
// --x-s3, ...) are not checked: that list grows over time and a name using one of them is
// harmless here, it simply does not exist.
func IsValidS3BucketName(bucket string) bool {
	if !s3BucketNameRegex.MatchString(bucket) {
		return false
	}

	// Adjacent periods are not allowed, and a name must not be formatted as an IP address.
	return !strings.Contains(bucket, "..") && net.ParseIP(bucket) == nil
}
