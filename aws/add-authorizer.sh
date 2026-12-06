#!/bin/bash
# Agrega validacion de JWT (Azure AD) al API Manager (API Gateway HTTP) de AndesStay.
#
# El API Gateway se crea en provision.sh como un proxy HTTP generico ("ANY /{proxy+}"),
# que deja pasar todo al BFF sin revisar el token. Con este script se agrega:
#   1. Un authorizer JWT (issuer y audience del tenant Azure AD del caso).
#   2. Una ruta protegida "ANY /api/{proxy+}" que apunta a la misma integracion del BFF.
#
# Resultado: la SPA y sus estaticos (/, /login, /*.js, ...) siguen publicos, y toda la
# API (/api/...) queda protegida a nivel del API Manager, que rechaza con 401 los tokens
# ausentes o invalidos y deja pasar los validos. El BFF mantiene su propia validacion como
# segunda linea de defensa.
#
# Es idempotente: si el authorizer o la ruta ya existen, los reutiliza.
#
# Uso: ./add-authorizer.sh
set -euo pipefail
export MSYS_NO_PATHCONV=1
export AWS_DEFAULT_REGION=${AWS_DEFAULT_REGION:-us-east-1}

# Mismos valores que usa el backend (application.yml) y el frontend (environment.aws.ts).
ISSUER=${AZURE_ISSUER_URI:-https://login.microsoftonline.com/5fb0afd3-b475-47e9-862b-1ce06143be35/v2.0}
AUDIENCE=${AZURE_API_AUDIENCE:-api://e2d52786-8292-433e-a464-d575268eca38}

API_ID=$(aws apigatewayv2 get-apis --query "Items[?Name=='andesstay-api']|[0].ApiId" --output text)
[ "$API_ID" != "None" ] || { echo "No se encontro el API 'andesstay-api'"; exit 1; }

# --- Authorizer JWT ---------------------------------------------------------------------
AUTH_ID=$(aws apigatewayv2 get-authorizers --api-id "$API_ID" --query "Items[?Name=='andesstay-jwt']|[0].AuthorizerId" --output text)
if [ "$AUTH_ID" = "None" ]; then
  AUTH_ID=$(aws apigatewayv2 create-authorizer --api-id "$API_ID" \
    --name andesstay-jwt --authorizer-type JWT \
    --identity-source '$request.header.Authorization' \
    --jwt-configuration "Issuer=${ISSUER},Audience=${AUDIENCE}" \
    --query AuthorizerId --output text)
  echo "Authorizer JWT creado: ${AUTH_ID}"
else
  echo "Authorizer JWT existente: ${AUTH_ID}"
fi

# --- Ruta protegida para la API --------------------------------------------------------
# La integracion existente es la del BFF (http://<eip>:8081/{proxy}).
INT_ID=$(aws apigatewayv2 get-integrations --api-id "$API_ID" --query 'Items[0].IntegrationId' --output text)

ROUTE_ID=$(aws apigatewayv2 get-routes --api-id "$API_ID" --query "Items[?RouteKey=='ANY /api/{proxy+}']|[0].RouteId" --output text)
if [ "$ROUTE_ID" = "None" ]; then
  ROUTE_ID=$(aws apigatewayv2 create-route --api-id "$API_ID" --route-key 'ANY /api/{proxy+}' \
    --target "integrations/$INT_ID" --authorization-type JWT --authorizer-id "$AUTH_ID" \
    --query RouteId --output text)
  echo "Ruta protegida creada: ${ROUTE_ID}"
else
  aws apigatewayv2 update-route --api-id "$API_ID" --route-id "$ROUTE_ID" \
    --authorization-type JWT --authorizer-id "$AUTH_ID" >/dev/null
  echo "Ruta protegida actualizada: ${ROUTE_ID}"
fi

API_URL=$(aws apigatewayv2 get-api --api-id "$API_ID" --query ApiEndpoint --output text)
echo ""
echo "Listo. La API ahora valida JWT a nivel del API Manager:"
echo "  ${API_URL}/api/...  -> 401 sin token, 200 con token valido"
echo "  issuer:   ${ISSUER}"
echo "  audience: ${AUDIENCE}"
echo ""
echo "Probar sin token (debe dar 401):"
echo "  curl -i ${API_URL}/api/catalog/units | head -n 1"
