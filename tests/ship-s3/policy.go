// Command policy sets the bucket policy client.sh's writer has: s3:PutObject
// and nothing else. Built in artio-ship's module, whose S3 client it uses.
//
//	policy <endpoint> <bucket> <file holding the root secret>
package main

import (
	"context"
	"log"
	"os"
	"strings"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/s3"
)

func main() {
	secret, err := os.ReadFile(os.Args[3])
	if err != nil {
		log.Fatal(err)
	}
	c := s3.New(s3.Options{
		Region: "us-east-1", BaseEndpoint: aws.String(os.Args[1]), UsePathStyle: true,
		Credentials: credentials.NewStaticCredentialsProvider("artio", strings.TrimSpace(string(secret)), ""),
	})
	if _, err := c.PutBucketPolicy(context.Background(), &s3.PutBucketPolicyInput{Bucket: aws.String(os.Args[2]),
		Policy: aws.String(`{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":["writer"]},` +
			`"Action":["s3:PutObject"],"Resource":["arn:aws:s3:::` + os.Args[2] + `/*"]}]}`)}); err != nil {
		log.Fatal(err)
	}
}
