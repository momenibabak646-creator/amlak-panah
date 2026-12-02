/// Column-safe query and update contract for offline synchronization.
///
/// The properties table has manager-only columns protected by column grants.
/// Never use select('*') for that table from an authenticated client.
const propertySyncSelect =
    'id,owner_id,title,property_type,deal_type,city,address,area,price,deposit,monthly_rent,bedrooms,description,features,status,created_at,phone,seller_name,document_type,building_age,parking,elevator,storage,latitude,longitude,transaction_type,neighborhood,file_code,updated_at,sold_at,expires_at,negotiable,assigned_to';

String syncSelectColumns(String table) =>
    table == 'properties' ? propertySyncSelect : '*';

Map<String, dynamic> buildSyncUpdatePayload(
  String table,
  Map<String, dynamic> payload,
) {
  final result = Map<String, dynamic>.from(payload);
  result.remove('id');
  result.remove('owner_id');
  result.remove('created_at');

  // assigned_to is intentionally insertable but not updateable by API roles.
  if (table == 'properties') result.remove('assigned_to');
  return result;
}
