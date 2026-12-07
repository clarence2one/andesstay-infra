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
# Azure AD v2.0 a veces emite el "aud" sin el prefijo "api://" (solo el GUID). Se aceptan
# ambas formas, igual que hace el AudienceValidator del backend.
if [[ "$AUDIENCE" == api://* ]]; then
  AUDIENCE_LIST="${AUDIENCE},${AUDIENCE#api://}"
else
  AUDIENCE_LIST="${AUDIENCE}"
fi

API_ID=$(aws apigatewayv2 get-apis --query "Items[?Name=='andesstay-api']|[0].ApiId" --output text)
[ "$API_ID" != "None" ] || { echo "No se encontro el API 'andesstay-api'"; exit 1; }

# --- Authorizer JWT ---------------------------------------------------------------------
AUTH_ID=$(aws apigatewayv2 get-authorizers --api-id "$API_ID" --query "Items[?Name=='andesstay-jwt']|[0].AuthorizerId" --output text)
if [ "$AUTH_ID" = "None" ]; then
  AUTH_ID=$(aws apigatewayv2 create-authorizer --api-id "$API_ID" \
    --name andesstay-jwt --authorizer-type JWT \
    --identity-source '$request.header.Authorization' \
    --jwt-configuration "Issuer=${ISSUER},Audience=${AUDIENCE_LIST}" \
    --query AuthorizerId --output text)
  echo "Authorizer JWT creado: ${AUTH_ID}"
else
  echo "Authorizer JWT existente: ${AUTH_ID}"
fi

# --- Ruta protegida para la API --------------------------------------------------------
# OJO: la ruta /api/{proxy+} debe reenviar CONSERVANDO el prefijo /api/. Por eso usa su
# propia integracion con URI http://<eip>:8081/api/{proxy}; la del proxy generico
# (http://<eip>:8081/{proxy}) recortaria el /api/ y el BFF no encontraria los endpoints.
BFF_INT_URI=$(aws apigatewayv2 get-integrations --api-id "$API_ID" \
  --query "Items[].IntegrationUri" --output text | tr '\t' '\n' \
  | grep -F '/{proxy}' | grep -vF '/api/{proxy}' | head -n 1)
[ -n "$BFF_INT_URI" ] || { echo "No se encontro la integracion del BFF"; exit 1; }
BFF_BASE="${BFF_INT_URI%/\{proxy\}}"

API_INT_ID=$(aws apigatewayv2 get-integrations --api-id "$API_ID" \
  --query "Items[?IntegrationUri=='${BFF_BASE}/api/{proxy}']|[0].IntegrationId" --output text)
if [ "$API_INT_ID" = "None" ]; then
  API_INT_ID=$(aws apigatewayv2 create-integration --api-id "$API_ID" \
    --integration-type HTTP_PROXY --integration-method ANY \
    --integration-uri "${BFF_BASE}/api/{proxy}" --payload-format-version 1.0 \
    --query IntegrationId --output text)
  echo "Integracion /api creada: ${API_INT_ID}"
fi

ROUTE_ID=$(aws apigatewayv2 get-routes --api-id "$API_ID" --query "Items[?RouteKey=='ANY /api/{proxy+}']|[0].RouteId" --output text)
if [ "$ROUTE_ID" = "None" ]; then
  ROUTE_ID=$(aws apigatewayv2 create-route --api-id "$API_ID" --route-key 'ANY /api/{proxy+}' \
    --target "integrations/$API_INT_ID" --authorization-type JWT --authorizer-id "$AUTH_ID" \
    --query RouteId --output text)
  echo "Ruta protegida creada: ${ROUTE_ID}"
else
  aws apigatewayv2 update-route --api-id "$API_ID" --route-id "$ROUTE_ID" \
    --target "integrations/$API_INT_ID" --authorization-type JWT --authorizer-id "$AUTH_ID" >/dev/null
  echo "Ruta protegida actualizada: ${ROUTE_ID}"
fi

# La ruta raiz "ANY /" se crea con una integracion sin barra final (http://<eip>:8081), lo
# que rompe el redirect de logout: al volver con "?state=..." el API Gateway devuelve 400.
ROOT_ROUTE_ID=$(aws apigatewayv2 get-routes --api-id "$API_ID" --query "Items[?RouteKey=='ANY /']|[0].RouteId" --output text)
if [ "$ROOT_ROUTE_ID" != "None" ]; then
  ROOT_INT_ID=$(aws apigatewayv2 get-routes --api-id "$API_ID" --query "Items[?RouteKey=='ANY /']|[0].Target" --output text | sed 's#integrations/##')
  aws apigatewayv2 update-integration --api-id "$API_ID" --integration-id "$ROOT_INT_ID" \
    --integration-uri "${BFF_BASE}/" >/dev/null
  echo "Ruta raiz corregida (barra final): ${ROOT_INT_ID}"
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
