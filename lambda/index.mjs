// Triggered by S3 ObjectCreated on uploads/. Marks the note as UPLOADED in DynamoDB.
// Object key format: uploads/<ownerId>/<noteId>/<fileName>
import { DynamoDBClient, UpdateItemCommand } from "@aws-sdk/client-dynamodb";

const ddb = new DynamoDBClient({});
const TABLE = process.env.TABLE_NAME;

export const handler = async (event) => {
  for (const record of event.Records ?? []) {
    const key = decodeURIComponent(record.s3.object.key.replace(/\+/g, " "));
    const [prefix, ownerId, noteId, ...rest] = key.split("/");
    if (prefix !== "uploads" || !ownerId || !noteId || rest.length === 0) {
      console.warn("Skipping unexpected key", key);
      continue;
    }

    await ddb.send(new UpdateItemCommand({
      TableName: TABLE,
      Key: { ownerId: { S: ownerId }, noteId: { S: noteId } },
      UpdateExpression: "SET #s = :s, sizeBytes = :size, uploadedAt = :t, s3Key = :k",
      ExpressionAttributeNames: { "#s": "status" },
      ExpressionAttributeValues: {
        ":s": { S: "UPLOADED" },
        ":size": { N: String(record.s3.object.size ?? 0) },
        ":t": { S: record.eventTime ?? new Date().toISOString() },
        ":k": { S: key },
      },
    }));
    console.log(JSON.stringify({ msg: "note uploaded", ownerId, noteId, key }));
  }
  return { ok: true };
};
