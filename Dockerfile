FROM node:24-alpine

WORKDIR /app

COPY package*.json ./
RUN npm ci

COPY . .

ENV DOTENV_PATH=/app/.env.development

RUN apk add --no-cache curl
RUN npx hardhat compile

EXPOSE 8545

COPY scripts/start-ethereum.sh /start.sh
RUN chmod +x /start.sh

CMD ["/start.sh"]