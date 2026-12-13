// AWS clients. Credentials come from AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY,
// which are Key Vault references resolved by the Function's managed identity.
import { DynamoDBClient } from "@aws-sdk/client-dynamodb";
import { S3Client } from "@aws-sdk/client-s3";

const region = process.env.AWS_REGION;

export const ddb = new DynamoDBClient({ region });
export const s3 = new S3Client({ region });
export const TABLE = process.env.NOTES_TABLE;
export const BUCKET = process.env.NOTES_BUCKET;
