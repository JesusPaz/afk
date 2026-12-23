package store

import (
	"context"
	"errors"

	"github.com/jackc/pgx/v5"
)

type PushToken struct {
	ClientID, Token string
	Sandbox         bool
}

// SetPushToken stores the device token of a client that is not revoked. A device has one address, so
// pairing it again moves the token to its new client and the earlier one stops waking it.
func (s *Store) SetPushToken(ctx context.Context, clientID, token string, sandbox bool) error {
	tx, err := s.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	// The row lock orders this against a revocation, which deletes the token.
	var id string
	err = tx.QueryRow(ctx, `SELECT id FROM clients WHERE id=$1 AND revoked_at IS NULL FOR SHARE`, clientID).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrUnauthorized
	}
	if err != nil {
		return err
	}
	if _, err = tx.Exec(ctx, `DELETE FROM push_tokens WHERE token=$1 AND client_id<>$2`, token, id); err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `INSERT INTO push_tokens(client_id,token,sandbox) VALUES($1,$2,$3)
 ON CONFLICT(client_id) DO UPDATE SET token=EXCLUDED.token,sandbox=EXCLUDED.sandbox,updated_at=now()`, clientID, token, sandbox)
	if err != nil {
		return err
	}
	return tx.Commit(ctx)
}
func (s *Store) ClearPushToken(ctx context.Context, clientID string) error {
	_, err := s.DB.Exec(ctx, `DELETE FROM push_tokens WHERE client_id=$1`, clientID)
	return err
}

// DropPushToken removes a token Apple rejected, unless the device registered another meanwhile.
func (s *Store) DropPushToken(ctx context.Context, t PushToken) error {
	_, err := s.DB.Exec(ctx, `DELETE FROM push_tokens WHERE client_id=$1 AND token=$2 AND sandbox=$3`, t.ClientID, t.Token, t.Sandbox)
	return err
}

// PushTokens returns the tokens of the named clients that belong to this host and are not revoked.
func (s *Store) PushTokens(ctx context.Context, hostID string, clientIDs []string) ([]PushToken, error) {
	rows, err := s.DB.Query(ctx, `SELECT client_id,token,sandbox FROM push_tokens JOIN clients ON clients.id=client_id
 WHERE host_id=$1 AND revoked_at IS NULL AND client_id=ANY($2)`, hostID, clientIDs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var tokens []PushToken
	for rows.Next() {
		var t PushToken
		if err := rows.Scan(&t.ClientID, &t.Token, &t.Sandbox); err != nil {
			return nil, err
		}
		tokens = append(tokens, t)
	}
	return tokens, rows.Err()
}
