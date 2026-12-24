package store

import "context"

// SetEnrollment opens or closes a host to new phones and revokes every client the Mac does not name.
// Opening replaces the code, so one learned from an earlier invitation stops working.
func (s *Store) SetEnrollment(ctx context.Context, hostID string, clients []string, open bool) (Host, error) {
	tx, err := s.DB.Begin(ctx)
	if err != nil {
		return Host{}, err
	}
	defer tx.Rollback(ctx)
	// The row lock orders this against RegisterClient. A closed host uses -infinity because a
	// registration that was already waiting has an earlier now().
	var h Host
	err = tx.QueryRow(ctx, `UPDATE hosts SET code=CASE WHEN $2 THEN $3 ELSE code END,
 enrollment_until=CASE WHEN $2 THEN now()+interval '5 minutes' ELSE '-infinity' END
 WHERE id=$1 RETURNING id,code,name`, hostID, open, code()).Scan(&h.ID, &h.Code, &h.Name)
	if err != nil {
		return Host{}, err
	}
	if _, err = tx.Exec(ctx, `UPDATE clients SET revoked_at=now() WHERE host_id=$1 AND revoked_at IS NULL AND NOT id=ANY($2)`, hostID, clients); err != nil {
		return Host{}, err
	}
	if _, err = tx.Exec(ctx, `DELETE FROM push_tokens USING clients WHERE client_id=clients.id AND host_id=$1 AND revoked_at IS NOT NULL`, hostID); err != nil {
		return Host{}, err
	}
	return h, tx.Commit(ctx)
}
